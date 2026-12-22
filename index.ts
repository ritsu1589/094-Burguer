// 094 Burguer — Edge Function "checkout" (v017 P2 Claude, NÃO deployada)
// Etapa de ligar o backend: é a ÚNICA porta de criar pedido do site.
//   1) valida Cloudflare Turnstile (mata robô/flood de telefones variados)
//   2) rate por IP via RPC registrar_tentativa_checkout (hash, sem IP cru)
//   3) chama criar_pedido com service_role (preço/total recalculados no SQL)
// Depois do deploy: sistema_flags.checkout_via_edge=true + revoke anon
// (passos no fim do supabase-setup-094.sql e no README do backend).
//
// Secrets (supabase secrets set ...):
//   TURNSTILE_SECRET_KEY      chave secreta do Turnstile (Cloudflare)
//   CHECKOUT_IP_SALT          texto aleatório longo p/ hash do IP
//   CHECKOUT_ALLOWED_ORIGIN   ex.: https://ritsu1589.github.io (CORS)
//   TURNSTILE_HOSTNAME        opcional; default = hostname do
//                             CHECKOUT_ALLOWED_ORIGIN. Token emitido pra
//                             outro domínio é recusado (hostname confere).
// SUPABASE_URL e SUPABASE_SERVICE_ROLE_KEY já vêm no ambiente da function.
// Deploy: supabase functions deploy checkout --no-verify-jwt
//   (--no-verify-jwt porque o cliente é anon; quem protege é Turnstile+IP+SQL)

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const TURNSTILE_SECRET = Deno.env.get("TURNSTILE_SECRET_KEY") ?? "";
const IP_SALT = Deno.env.get("CHECKOUT_IP_SALT") ?? "";
const ALLOWED_ORIGIN = Deno.env.get("CHECKOUT_ALLOWED_ORIGIN") ?? "*";
const TURNSTILE_HOSTNAME = (Deno.env.get("TURNSTILE_HOSTNAME") ?? "").trim().toLowerCase();
const LIMITE_IP_HORA = 20; // tentativas/hora/IP (NAT compartilhado tem folga)

function cors(req: Request): HeadersInit {
  const origin = req.headers.get("origin") ?? "";
  const allow = ALLOWED_ORIGIN === "*" || origin === ALLOWED_ORIGIN
    ? (ALLOWED_ORIGIN === "*" ? "*" : origin)
    : ALLOWED_ORIGIN;
  return {
    "Access-Control-Allow-Origin": allow,
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Allow-Headers": "content-type, apikey, authorization",
    "Vary": "Origin",
  };
}
function json(req: Request, status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...cors(req), "Content-Type": "application/json" },
  });
}
// IP do cliente: prefere cf-connecting-ip (posto pela borda Cloudflare).
// x-forwarded-for: NUNCA o primeiro (é o que o cliente pode forjar —
// "X-Forwarded-For: 1.2.3.4" trocaria de balde a cada pedido e furava o
// rate). Vale o ÚLTIMO da lista, acrescentado pelo proxy confiável mais
// próximo. Teste documentado no README (forjar o 1º não muda o balde).
function ipValido(ip: string): boolean {
  return /^[0-9]{1,3}(\.[0-9]{1,3}){3}$/.test(ip) ||
    (/^[0-9a-fA-F:]+$/.test(ip) && ip.includes(":"));
}
function ipDoCliente(req: Request): string {
  const cf = (req.headers.get("cf-connecting-ip") ?? "").trim();
  if (ipValido(cf)) return cf;
  const real = (req.headers.get("x-real-ip") ?? "").trim();
  if (ipValido(real)) return real;
  const partes = (req.headers.get("x-forwarded-for") ?? "")
    .split(",").map((p) => p.trim()).filter(Boolean);
  const ultimo = partes[partes.length - 1] ?? "";
  return ipValido(ultimo) ? ultimo : "";
}
function hostnameEsperado(): string {
  if (TURNSTILE_HOSTNAME) return TURNSTILE_HOSTNAME;
  try { return new URL(ALLOWED_ORIGIN).hostname.toLowerCase(); }
  catch { return ""; }
}
async function hashIp(ip: string): Promise<string> {
  const dados = new TextEncoder().encode(IP_SALT + "|" + ip);
  const buf = await crypto.subtle.digest("SHA-256", dados);
  return [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
async function rpc(fn: string, body: unknown): Promise<{ ok: boolean; data: any }> {
  const r = await fetch(`${SUPABASE_URL.replace(/\/$/, "")}/rest/v1/rpc/${fn}`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      apikey: SERVICE_KEY,
      Authorization: `Bearer ${SERVICE_KEY}`,
    },
    body: JSON.stringify(body),
  });
  const data = await r.json().catch(() => null);
  return { ok: r.ok, data };
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors(req) });
  if (req.method !== "POST") return json(req, 405, { message: "Método não permitido" });
  if (!SUPABASE_URL || !SERVICE_KEY || !TURNSTILE_SECRET || !IP_SALT ||
      !hostnameEsperado()) { // sem domínio esperado não dá pra conferir o token

    return json(req, 503, { message: "Checkout indisponível no momento" });
  }
  const texto = await req.text();
  if (texto.length > 20000) return json(req, 413, { message: "Pedido grande demais" });
  let corpo: any;
  try { corpo = JSON.parse(texto); } catch { return json(req, 400, { message: "Pedido inválido" }); }
  const pedido = corpo?.p;
  const token = String(corpo?.turnstile_token ?? "");
  if (!pedido || typeof pedido !== "object" || Array.isArray(pedido)) {
    return json(req, 400, { message: "Pedido inválido" });
  }
  if (!token) return json(req, 403, { message: "Confirme que você não é um robô" });

  // 1) Turnstile (token é de uso único e expira em ~5 min)
  const ip = ipDoCliente(req);
  const form = new FormData();
  form.append("secret", TURNSTILE_SECRET);
  form.append("response", token);
  if (ip) form.append("remoteip", ip);
  const ver = await fetch("https://challenges.cloudflare.com/turnstile/v0/siteverify", {
    method: "POST", body: form,
  }).then((r) => r.json()).catch(() => null);
  if (!ver?.success) {
    return json(req, 403, { message: "Confirme que você não é um robô e tente de novo" });
  }
  // token tem que ter sido emitido pro NOSSO domínio (widget de outro
  // site com a mesma conta não vale aqui)
  if (String(ver.hostname ?? "").toLowerCase() !== hostnameEsperado()) {
    return json(req, 403, { message: "Confirme que você não é um robô e tente de novo" });
  }

  // 2) rate por IP (conta tentativa, mesmo se o pedido for recusado depois)
  const rate = await rpc("registrar_tentativa_checkout", {
    p_ip_hash: await hashIp(ip || "sem-ip"), p_limite: LIMITE_IP_HORA,
  });
  if (!rate.ok) return json(req, 503, { message: "Checkout indisponível no momento" });
  if (rate.data !== true) {
    return json(req, 429, { message: "Muitos pedidos em pouco tempo — aguarde um pouco ou fale com a loja" });
  }

  // 3) criar_pedido via service_role: toda validação/preço continua no SQL.
  //    Campos extras do payload (ex.: pago) são ignorados pela função.
  const criado = await rpc("criar_pedido", { p: pedido });
  if (!criado.ok) {
    const msg = String(criado.data?.message ?? "Não consegui enviar o pedido");
    return json(req, 400, { message: msg });
  }
  return json(req, 200, criado.data);
});
