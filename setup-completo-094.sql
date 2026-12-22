-- ============================================================
-- 094 Burguer — backend SEM pagamento (22/12/2026, v017 P2 Claude)
-- Rodar inteiro no SQL Editor do projeto Supabase da 094 quando
-- o Thiago decidir a conta (2 projetos grátis ocupados: VOLK+Gênesis).
-- Pagamento: só dinheiro / maquininha / Pix DEMONSTRAÇÃO / balcão (manual).
-- Pix real entra depois da venda, na conta do dono.
--
-- Segurança (mesma fórmula da Gênesis, testada com conta falsa):
--  * Cliente NÃO lê nem escreve tabela nenhuma direto (RLS sem policy pública
--    em pedidos/cupons; cardápio/config são leitura pública).
--  * Cliente só chama criar_pedido() / acompanhar_pedido() / cancelar_pedido(),
--    que validam tudo e recalculam o total a partir do cardápio DO SERVIDOR.
--    Preço vindo do navegador é ignorado. pago_em NUNCA vem do cliente.
--  * Dono é por user_id na tabela donos (e-mail sozinho NÃO dá acesso).
--  * Assinatura: trial de 29 dias a partir deste setup + CARÊNCIA de 3 dias
--    após o maior entre trial_ate/pago_ate (na carência o dono continua
--    vendo/operando pedidos; bloqueada=true fecha na hora, sem carência).
--    Passada a carência, criar_pedido, status, manual e as policies fecham.
--    Dono só LÊ a assinatura; quem renova é SQL Editor/service role com
--    select public.renovar_assinatura('<pagamento_id>', 29);
--    IDEMPOTENTE por pagamento_id (tabela pagamentos_assinatura, PK):
--    webhook/retry com o mesmo pagamento_id devolve o mesmo pago_ate e
--    NÃO soma dias de novo. Renovação manual: invente um id único
--    (ex.: 'manual-2026-12-22'); repetir o id não renova 2x.
--    pago_ate = greatest(now,trial,pago)+29d (antes de vencer não perde
--    dia; na carência conta de agora).
--  * Numeração sequencial do servidor (sequence), nunca repete.
--
-- PASSOS MANUAIS OBRIGATÓRIOS no painel Supabase (não dá pra fazer em SQL):
--  1. Authentication > Providers > Email: DESLIGAR "Allow new users to
--     sign up". Authentication: manter "Allow anonymous sign-ins" DESLIGADO.
--     Sem isso, qualquer um cria conta (não vira dono, mas é porta aberta).
--  2. Authentication > Users > Add user: criar o login do dono
--     (ex.: lojista@094burguer.app, senha forte no cofre).
--  3. Copiar o UUID desse usuário e rodar no SQL Editor:
--       insert into public.donos (user_id, email)
--       values ('<UUID-DO-USUARIO>', 'lojista@094burguer.app');
--     Só quem está em donos é dono. Trocar o e-mail não transfere acesso.
--  4. Rodar seed-cardapio-094.sql (do nothing: re-rodar não sobrescreve
--     preço que o dono já editou).
-- ============================================================

create extension if not exists pgcrypto;

-- ---------- loja / config ----------
create table if not exists public.loja_config (
  id int primary key check (id = 1),
  nome text not null default '094 Burguer',
  abre time not null default '18:20',
  fecha time not null default '23:30',
  taxa_entrega numeric(10,2) not null default 5 check (taxa_entrega >= 0),
  gratis_acima numeric(10,2) not null default 100 check (gratis_acima >= 0),
  pedido_minimo numeric(10,2) not null default 0 check (pedido_minimo >= 0),
  preparo_min int not null default 25 check (preparo_min between 0 and 600),
  entrega_min int not null default 40 check (entrega_min between 0 and 600),
  pausado boolean not null default false,
  pausa_msg text not null default 'Pausa rápida na cozinha — voltamos já!',
  aceita_prepedido boolean not null default true,
  endereco text not null default 'Rua Alagoas, 44 · Mutirão · Itupiranga/PA',
  whatsapp text not null default '',
  updated_at timestamptz not null default now()
);
insert into public.loja_config (id) values (1) on conflict (id) do nothing;

-- ---------- donos (por user_id; e-mail é só anotação) ----------
create table if not exists public.donos (
  user_id uuid primary key references auth.users(id) on delete cascade,
  email text not null default '',
  created_at timestamptz not null default now()
);

-- ---------- assinatura / mensalidade / trial ----------
-- Trial de 29 dias começa quando este setup roda pela 1ª vez
-- (re-rodar NÃO renova). Se o setup rodar muito antes da venda,
-- ajustar trial_ate no SQL Editor na entrega.
create table if not exists public.assinatura (
  id int primary key check (id = 1),
  trial_ate timestamptz not null default (now() + interval '29 days'),
  pago_ate timestamptz,
  bloqueada boolean not null default false,
  valor_mensal numeric(10,2) check (valor_mensal is null or valor_mensal >= 0),
  updated_at timestamptz not null default now()
);
insert into public.assinatura (id) values (1) on conflict (id) do nothing;

-- Registro de cada renovação paga: pagamento_id é a chave de idempotência
-- (id do Pix/webhook/provedor). Mesmo id = mesma renovação, nunca soma 2x.
create table if not exists public.pagamentos_assinatura (
  pagamento_id text primary key
    check (char_length(btrim(pagamento_id)) between 3 and 200),
  dias int not null check (dias between 1 and 366),
  pago_ate_resultante timestamptz not null,
  created_at timestamptz not null default now()
);

-- ---------- cardápio (fonte da verdade de preço) ----------
create table if not exists public.categorias (
  id text primary key,
  nome text not null,
  ordem int not null default 0,
  ativa boolean not null default true
);
create table if not exists public.itens (
  id text primary key,
  categoria_id text not null references public.categorias(id),
  nome text not null,
  preco numeric(10,2) not null check (preco >= 0),
  descricao text not null default '',
  badge text not null default '',
  esgotado boolean not null default false,
  ativo boolean not null default true,
  ordem int not null default 0,
  -- grupos de opções permitidos p/ este item, ex.: ["ponto","pao","adicionais","retirar"]
  grupos jsonb not null default '[]'
);
create table if not exists public.grupos_opcoes (
  id text primary key,
  nome text not null,
  obrigatorio boolean not null default false,
  min_escolhas int not null default 0 check (min_escolhas >= 0),
  max_escolhas int not null default 1 check (max_escolhas >= 1)
);
create table if not exists public.opcoes (
  grupo_id text not null references public.grupos_opcoes(id) on delete cascade,
  id text not null,
  nome text not null,
  preco numeric(10,2) not null default 0 check (preco >= 0),
  ativa boolean not null default true,
  primary key (grupo_id, id)
);
create table if not exists public.cupons (
  codigo text primary key,
  tipo text not null check (tipo in ('percentual','fixo','entrega')),
  valor numeric(10,2) not null default 0 check (valor >= 0),
  minimo numeric(10,2) not null default 0 check (minimo >= 0),
  validade date,
  limite_usos int not null default 0 check (limite_usos >= 0), -- 0 = sem limite
  limite_por_telefone int not null default 0 check (limite_por_telefone >= 0), -- 0 = sem limite
  usos int not null default 0 check (usos >= 0),
  ativo boolean not null default true
);
alter table public.cupons add column if not exists limite_por_telefone int not null default 0;
-- BEMVINDO10 nasce 1x por telefone NO SEED (insert do nothing).
-- Re-rodar este setup NÃO repõe/altera limite que o dono mudou no painel
-- (v016: sem update aqui de propósito).

-- ---------- flags internas / anti-flood da Edge Function ----------
-- checkout_via_edge: quando true, criar_pedido sai do anon/authenticated
-- (só a Edge Function checkout, com Turnstile+rate por IP, chama via
-- service_role). A flag mora no banco pra re-rodar o setup NÃO reabrir
-- o anon sem querer. Ligar = update ... set ativo=true + revoke (README).
create table if not exists public.sistema_flags (
  chave text primary key,
  ativo boolean not null default false,
  updated_at timestamptz not null default now()
);
insert into public.sistema_flags (chave, ativo) values ('checkout_via_edge', false)
on conflict (chave) do nothing;
-- tentativas de checkout por IP (hash, nunca IP cru); só service_role/RPC.
create table if not exists public.checkout_tentativas (
  id bigint generated always as identity primary key,
  ip_hash text not null check (char_length(ip_hash) between 16 and 128),
  created_at timestamptz not null default now()
);
create index if not exists checkout_tentativas_ip_idx
  on public.checkout_tentativas (ip_hash, created_at desc);

-- ---------- pedidos ----------
create sequence if not exists public.pedido_num_seq start 1;
create table if not exists public.pedidos (
  id uuid primary key default gen_random_uuid(),
  num bigint not null unique default nextval('public.pedido_num_seq'),
  -- código secreto do cliente p/ acompanhar/cancelar sem login (não é o num)
  codigo_acompanhamento text not null unique default encode(gen_random_bytes(12),'hex'),
  -- idempotência do checkout: mesmo UUID reenviado (resposta perdida/retry)
  -- devolve o pedido já criado em vez de duplicar. UNIQUE é a trava final.
  idempotencia_key uuid unique,
  status text not null default 'recebido'
    check (status in ('recebido','confirmado','preparo','pronto','saiu','entregue','retirado','cancelado')),
  tipo text not null check (tipo in ('entrega','retirada')),
  cliente_nome text not null check (char_length(cliente_nome) between 1 and 80),
  -- '' só em pedido manual de balcão (dono lança sem telefone)
  cliente_fone text not null default '' check (cliente_fone = '' or cliente_fone ~ '^[0-9]{10,11}$'),
  endereco jsonb,                       -- {rua,bairro,ref} remontado/limitado no servidor
  prepedido_para timestamptz,           -- null = pra já
  pagamento_forma text not null
    check (pagamento_forma in ('dinheiro','maquininha','pix_demo','balcao')),
  troco_para numeric(10,2) check (troco_para is null or (troco_para >= 0 and troco_para <> 'NaN'::numeric)),
  -- pago_em só o dono marca (dono_marcar_pago); cliente nunca nasce pago
  pago_em timestamptz,
  pago_por uuid references auth.users(id) on delete set null,
  cupom_codigo text,
  subtotal numeric(10,2) not null check (subtotal >= 0),
  desconto numeric(10,2) not null default 0 check (desconto >= 0),
  taxa numeric(10,2) not null default 0 check (taxa >= 0),
  total numeric(10,2) not null check (total >= 0),
  obs text not null default '' check (char_length(obs) <= 300),
  origem text not null default 'site' check (origem in ('site','manual','simulado')),
  historico jsonb not null default '[]',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.pedidos add column if not exists pago_em timestamptz;
alter table public.pedidos add column if not exists pago_por uuid references auth.users(id) on delete set null;
-- projeto criado com o setup antigo: atualiza as travas de status/pagamento/fone
do $$
begin
  alter table public.pedidos drop constraint if exists pedidos_status_check;
  alter table public.pedidos add constraint pedidos_status_check
    check (status in ('recebido','confirmado','preparo','pronto','saiu','entregue','retirado','cancelado'));
  alter table public.pedidos drop constraint if exists pedidos_pagamento_forma_check;
  alter table public.pedidos add constraint pedidos_pagamento_forma_check
    check (pagamento_forma in ('dinheiro','maquininha','pix_demo','balcao'));
  alter table public.pedidos drop constraint if exists pedidos_cliente_fone_check;
  alter table public.pedidos add constraint pedidos_cliente_fone_check
    check (cliente_fone = '' or cliente_fone ~ '^[0-9]{10,11}$');
exception when others then
  raise notice 'travas de pedidos não reaplicadas (conferir manualmente): %', sqlerrm;
end $$;
create table if not exists public.pedido_itens (
  id bigint generated always as identity primary key,
  pedido_id uuid not null references public.pedidos(id) on delete cascade,
  item_id text not null,
  nome text not null,                   -- snapshot
  qtd int not null check (qtd between 1 and 20),
  unit numeric(10,2) not null check (unit >= 0),  -- snapshot calculado no servidor
  opcoes jsonb not null default '[]',   -- [{grupo,opcao,nome,preco}] snapshot
  obs text not null default '' check (char_length(obs) <= 140)
);
create index if not exists pedidos_created_idx on public.pedidos (created_at desc);
create index if not exists pedidos_status_idx on public.pedidos (status, created_at desc);
create index if not exists pedidos_fone_created_idx on public.pedidos (cliente_fone, created_at desc);
create index if not exists pedidos_cupom_fone_idx on public.pedidos (cupom_codigo, cliente_fone);
create index if not exists pedido_itens_pedido_idx on public.pedido_itens (pedido_id);

-- ---------- dono / assinatura (security definer p/ ler tabela fechada) ----------
create or replace function public.eh_dono() returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null
     and exists (select 1 from public.donos d where d.user_id = auth.uid())
$$;

-- ativa = dentro do trial/pago OU na carência de 3 dias após o vencimento
-- (maior entre trial_ate e pago_ate, +3d). bloqueada fecha sem carência.
create or replace function public.assinatura_ativa() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.assinatura a
     where a.id = 1 and not a.bloqueada
       and greatest(a.trial_ate, coalesce(a.pago_ate, a.trial_ate))
           + interval '3 days' > now())
$$;

-- true só na janela de carência (vencida, mas ainda operando) — pro painel
-- avisar "venceu, renove em até 3 dias" sem fechar a loja de surpresa.
create or replace function public.assinatura_em_carencia() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.assinatura a
     where a.id = 1 and not a.bloqueada
       and greatest(a.trial_ate, coalesce(a.pago_ate, a.trial_ate)) <= now()
       and greatest(a.trial_ate, coalesce(a.pago_ate, a.trial_ate))
           + interval '3 days' > now())
$$;

-- Renovação IDEMPOTENTE por pagamento_id (SQL Editor/service role apenas;
-- dono NÃO chama): select public.renovar_assinatura('<pagamento_id>', 29);
-- Mesmo pagamento_id de novo (retry de webhook, clique duplo, reprocessar)
-- devolve o pago_ate já registrado e NÃO soma dias outra vez — a trava é
-- a PK de pagamentos_assinatura + advisory lock por pagamento_id.
-- pago_ate = greatest(now(), trial_ate, pago_ate) + dias: renovar antes
-- de vencer soma a partir do vencimento (não perde dia); renovar vencido/
-- na carência soma a partir de agora. Não mexe em bloqueada de propósito:
-- desbloquear é decisão separada (update assinatura set bloqueada=false).
-- A assinatura antiga renovar_assinatura(int) é removida: sem pagamento_id
-- não há como ser idempotente.
drop function if exists public.renovar_assinatura(int);
create or replace function public.renovar_assinatura(
  p_pagamento_id text, p_dias int default 29)
returns timestamptz
language plpgsql security definer set search_path = public as $$
declare v_id text := btrim(coalesce(p_pagamento_id,''));
        v_ate timestamptz;
begin
  if char_length(v_id) < 3 or char_length(v_id) > 200 then
    raise exception 'pagamento_id inválido';
  end if;
  if p_dias is null or p_dias < 1 or p_dias > 366 then
    raise exception 'Dias de renovação inválidos';
  end if;
  -- serializa retries simultâneos do mesmo pagamento
  perform pg_advisory_xact_lock(
    hashtextextended('094:renovar:' || v_id, 0));
  select pago_ate_resultante into v_ate
    from public.pagamentos_assinatura where pagamento_id = v_id;
  if found then return v_ate; end if;  -- já renovado: idempotente
  update public.assinatura
     set pago_ate = greatest(now(), trial_ate, coalesce(pago_ate, trial_ate))
                    + make_interval(days => p_dias),
         updated_at = now()
   where id = 1
  returning pago_ate into v_ate;
  if v_ate is null then raise exception 'Assinatura não configurada'; end if;
  insert into public.pagamentos_assinatura
    (pagamento_id, dias, pago_ate_resultante)
  values (v_id, p_dias, v_ate)
  on conflict (pagamento_id) do nothing;
  -- corrida fora do lock (não deveria): vale o registro que ficou
  select pago_ate_resultante into v_ate
    from public.pagamentos_assinatura where pagamento_id = v_id;
  return v_ate;
end $$;

-- ---------- RLS: tudo fechado; dono+assinatura opera; público só cardápio ----------
alter table public.loja_config   enable row level security;
alter table public.donos         enable row level security;
alter table public.assinatura    enable row level security;
alter table public.categorias    enable row level security;
alter table public.itens         enable row level security;
alter table public.grupos_opcoes enable row level security;
alter table public.opcoes        enable row level security;
alter table public.cupons        enable row level security;
alter table public.pedidos       enable row level security;
alter table public.pedido_itens  enable row level security;
alter table public.sistema_flags enable row level security;
alter table public.checkout_tentativas enable row level security;
alter table public.pagamentos_assinatura enable row level security;
-- sistema_flags/checkout_tentativas: NENHUMA policy (só service role/RPC).

-- donos: NENHUMA policy (só SQL Editor/service role mexe).
-- assinatura: dono só LÊ (pra ver dias/vencimento mesmo vencida);
-- renovar/bloquear é SQL Editor/service role, nunca o próprio dono.
drop policy if exists assinatura_dono_select on public.assinatura;
create policy assinatura_dono_select on public.assinatura
  for select using (public.eh_dono());

do $$
declare t text;
begin
  foreach t in array array['loja_config','categorias','itens','grupos_opcoes','opcoes','cupons']
  loop
    execute format('drop policy if exists %I_dono on public.%I', t, t);
    execute format('create policy %I_dono on public.%I for all '
                   'using (public.eh_dono() and public.assinatura_ativa()) '
                   'with check (public.eh_dono() and public.assinatura_ativa())', t, t);
  end loop;
end $$;

-- pedidos/pedido_itens: dono só LÊ direto (painel/realtime). Escrever é só
-- pelas funções dono_* (status/pago/manual) — insert/update/delete direto
-- do authenticated está revogado abaixo (v016), mesmo sendo dono.
drop policy if exists pedidos_dono on public.pedidos;
drop policy if exists pedidos_dono_select on public.pedidos;
create policy pedidos_dono_select on public.pedidos
  for select using (public.eh_dono() and public.assinatura_ativa());
drop policy if exists pedido_itens_dono on public.pedido_itens;
drop policy if exists pedido_itens_dono_select on public.pedido_itens;
create policy pedido_itens_dono_select on public.pedido_itens
  for select using (public.eh_dono() and public.assinatura_ativa());

-- Cardápio público de leitura (preço já é público na vitrine; pedido é que é fechado).
-- Assinatura vencida fecha também a vitrine do servidor.
drop policy if exists categorias_pub on public.categorias;
create policy categorias_pub on public.categorias for select using (ativa and public.assinatura_ativa());
drop policy if exists itens_pub on public.itens;
create policy itens_pub on public.itens for select using (ativo and public.assinatura_ativa());
drop policy if exists grupos_pub on public.grupos_opcoes;
create policy grupos_pub on public.grupos_opcoes for select using (public.assinatura_ativa());
drop policy if exists opcoes_pub on public.opcoes;
create policy opcoes_pub on public.opcoes for select using (ativa and public.assinatura_ativa());
drop policy if exists config_pub on public.loja_config;
create policy config_pub on public.loja_config for select using (public.assinatura_ativa());
-- cupons, pedidos, donos: NENHUMA policy pública.

revoke all on public.donos, public.assinatura, public.sistema_flags,
              public.checkout_tentativas, public.pagamentos_assinatura
  from anon, authenticated;
grant select on public.assinatura to authenticated;
grant select on public.loja_config, public.categorias, public.itens,
                public.grupos_opcoes, public.opcoes to anon, authenticated;
grant select, insert, update, delete on public.loja_config, public.categorias,
      public.itens, public.grupos_opcoes, public.opcoes, public.cupons
  to authenticated;
-- pedidos: leitura do dono; escrita só via funções dono_* (security definer)
revoke insert, update, delete on public.pedidos, public.pedido_itens
  from anon, authenticated;
grant select on public.pedidos, public.pedido_itens to authenticated;
revoke all on sequence public.pedido_num_seq from anon, authenticated;

-- ---------- núcleo de criação (site e manual compartilham a validação) ----------
-- NÃO é chamável de fora (revoke no fim): só criar_pedido (cliente) e
-- dono_criar_pedido_manual (dono) chegam aqui, com a origem fixada por elas.
-- payload: {tipo, nome, fone, endereco:{rua,bairro,ref}, pagamento, troco_para,
--           cupom, obs, prepedido_para (ISO com fuso), idempotencia_key (uuid),
--           itens:[{item_id,qtd,obs,opcoes:[{grupo,opcao}]}]}
create or replace function public.criar_pedido_interno(p jsonb, p_origem text)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  cfg public.loja_config%rowtype;
  v_tipo text := p->>'tipo';
  v_nome text := btrim(coalesce(p->>'nome',''));
  v_fone text := regexp_replace(coalesce(p->>'fone',''), '[^0-9]', '', 'g');
  v_pag  text := nullif(btrim(coalesce(p->>'pagamento','')),'');
  v_troco_txt text := nullif(btrim(coalesce(p->>'troco_para','')),'');
  v_troco numeric;
  v_cupom_cod text := nullif(upper(btrim(coalesce(p->>'cupom',''))),'');
  v_itens jsonb := coalesce(p->'itens','[]'::jsonb);
  v_pre_txt text := nullif(btrim(coalesce(p->>'prepedido_para','')),'');
  v_pre timestamptz;
  v_idem_txt text := nullif(btrim(coalesce(p->>'idempotencia_key','')),'');
  v_endereco jsonb;
  linha jsonb; opc jsonb;
  it public.itens%rowtype; gr public.grupos_opcoes%rowtype; op public.opcoes%rowtype;
  cp public.cupons%rowtype;
  v_subtotal numeric := 0; v_desconto numeric := 0; v_taxa numeric := 0; v_total numeric := 0;
  v_unit numeric; v_qtd int; v_qtd_total int := 0; v_qtd_por_item jsonb := '{}'::jsonb;
  v_opcoes_snap jsonb; v_linhas jsonb := '[]'::jsonb;
  v_pedido public.pedidos%rowtype;
  v_status text;
begin
  if p is null or jsonb_typeof(p) <> 'object' then raise exception 'Pedido inválido'; end if;
  if p_origem not in ('site','manual') then raise exception 'Origem inválida'; end if;

  -- validações básicas (null explícito: "x not in (...)" com null não entra no if)
  if v_tipo is null or v_tipo not in ('entrega','retirada') then
    raise exception 'Tipo de pedido inválido';
  end if;
  if v_nome = '' and p_origem = 'manual' then v_nome := 'Balcão'; end if;
  if char_length(v_nome) < 1 or char_length(v_nome) > 80 then
    raise exception 'Informe seu nome';
  end if;
  if v_fone = '' and p_origem = 'site' then
    raise exception 'Informe um WhatsApp válido com DDD';
  end if;
  if v_fone <> '' then
    -- site: celular com DDD = 11 dígitos e 9 na frente (igual ao front);
    -- manual do dono aceita também fixo de 10 dígitos.
    if (p_origem = 'site' and v_fone !~ '^[0-9]{11}$')
       or (p_origem <> 'site' and v_fone !~ '^[0-9]{10,11}$')
       or substring(v_fone from 1 for 2)::int < 11
       or (char_length(v_fone) = 11 and substring(v_fone from 3 for 1) <> '9')
       or v_fone ~ '^([0-9])\1+$'                       -- 99999999999 etc.
       or v_fone in ('1234567890','12345678901','01234567890','09876543210') then
      raise exception 'Informe um WhatsApp válido com DDD';
    end if;
  end if;
  if v_pag is null and p_origem = 'manual' then v_pag := 'balcao'; end if;
  if v_pag is null or v_pag not in ('dinheiro','maquininha','pix_demo','balcao') then
    raise exception 'Forma de pagamento inválida';
  end if;
  if v_pag = 'balcao' and p_origem <> 'manual' then
    raise exception 'Forma de pagamento inválida';
  end if;
  -- troco: só número finito bem formado ('NaN'/'Infinity'/texto são recusados)
  if v_troco_txt is not null then
    if v_troco_txt !~ '^-?[0-9]{1,9}(\.[0-9]{1,2})?$' then
      raise exception 'Informe um valor de troco válido';
    end if;
    v_troco := v_troco_txt::numeric;
    if v_troco < 0 then raise exception 'Informe um valor de troco válido'; end if;
  end if;

  -- idempotência: trava por chave serializa retries simultâneos;
  -- o UNIQUE continua sendo a trava final.
  if v_idem_txt is not null then
    if v_idem_txt !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
      raise exception 'Chave de pedido inválida';
    end if;
    perform pg_advisory_xact_lock(hashtextextended('094:idempotencia:' || lower(v_idem_txt), 0));
    select * into v_pedido from public.pedidos where idempotencia_key = v_idem_txt::uuid;
    if found then
      if v_pedido.origem <> p_origem
         or (p_origem = 'site' and v_pedido.cliente_fone <> v_fone) then
        raise exception 'Pedido duplicado';
      end if;
      return jsonb_build_object('id', v_pedido.id, 'num', v_pedido.num,
        'codigo', v_pedido.codigo_acompanhamento, 'status', v_pedido.status,
        'origem', v_pedido.origem, 'pago', v_pedido.pago_em is not null,
        'subtotal', v_pedido.subtotal, 'desconto', v_pedido.desconto,
        'taxa', v_pedido.taxa, 'total', v_pedido.total, 'duplicado', true);
    end if;
  end if;

  -- assinatura vencida/bloqueada: sistema fechado (trial 29d ou pago_ate)
  if not public.assinatura_ativa() then
    raise exception 'Loja indisponível no momento';
  end if;

  -- anti-flood: trava por telefone + no máximo 5 pedidos do site por hora
  -- (cancelados CONTAM — criar-e-cancelar não zera o teto; manual não conta).
  -- Telefone variado é barrado na Edge Function (Turnstile + rate por IP).
  if v_fone <> '' then
    perform pg_advisory_xact_lock(hashtextextended('094:fone:' || v_fone, 0));
  end if;
  if p_origem = 'site' and (
       select count(*) from public.pedidos
        where cliente_fone = v_fone and origem = 'site'
          and created_at > now() - interval '1 hour') >= 5 then
    raise exception 'Muitos pedidos em pouco tempo — aguarde um pouco ou fale com a loja';
  end if;

  select * into cfg from public.loja_config where id = 1;
  if not found then raise exception 'Loja não configurada'; end if;

  -- pré-pedido: aceito? futuro? dentro do horário (America/Belem)?
  if v_pre_txt is not null then
    -- fuso OBRIGATÓRIO (Z ou offset ±HH:MM): sem fuso, o cast usaria o
    -- timezone da sessão e o pré-pedido cairia horas fora do combinado.
    if v_pre_txt !~* 'T[0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?(Z|[+-][0-9]{2}(:?[0-9]{2})?)$' then
      raise exception 'Horário de pré-pedido precisa de fuso (ISO com Z ou offset)';
    end if;
    begin
      v_pre := v_pre_txt::timestamptz;
    exception when others then
      raise exception 'Horário de pré-pedido inválido';
    end;
    if v_pre <= now() then raise exception 'Horário de pré-pedido já passou'; end if;
    if v_pre > now() + interval '7 days' then
      raise exception 'Pré-pedido só até 7 dias à frente';
    end if;
    if p_origem = 'site' then
      if not cfg.aceita_prepedido then
        raise exception 'A loja não aceita pré-pedido no momento';
      end if;
      -- antecedência mínima: loja pausada = 1h (cozinha voltando);
      -- senão o tempo de preparo configurado. Manual do dono é isento.
      if v_pre < now() + make_interval(mins =>
           case when cfg.pausado then greatest(60, cfg.preparo_min)
                else cfg.preparo_min end) then
        raise exception 'Pré-pedido precisa de pelo menos % min de antecedência',
          case when cfg.pausado then greatest(60, cfg.preparo_min)
               else cfg.preparo_min end;
      end if;
      if not (case
        when cfg.abre = cfg.fecha then true                     -- 24h (decisão a confirmar)
        when cfg.abre < cfg.fecha
          then (v_pre at time zone 'America/Belem')::time >= cfg.abre
           and (v_pre at time zone 'America/Belem')::time <  cfg.fecha
        else (v_pre at time zone 'America/Belem')::time >= cfg.abre
          or (v_pre at time zone 'America/Belem')::time <  cfg.fecha end) then
        raise exception 'Pré-pedido fora do horário de funcionamento';
      end if;
    end if;
  elsif p_origem = 'site' then
    -- pra já: loja aberta e sem pausa (manual ignora pausa/fechada)
    if cfg.pausado or not (case
        when cfg.abre = cfg.fecha then true
        when cfg.abre < cfg.fecha
          then (now() at time zone 'America/Belem')::time >= cfg.abre
           and (now() at time zone 'America/Belem')::time <  cfg.fecha
        else (now() at time zone 'America/Belem')::time >= cfg.abre
          or (now() at time zone 'America/Belem')::time <  cfg.fecha end) then
      if not cfg.aceita_prepedido then raise exception 'Loja fechada no momento'; end if;
      raise exception 'Loja fechada — escolha um horário de pré-pedido';
    end if;
  end if;

  -- endereço remontado e limitado no servidor (nunca o JSON cru do cliente)
  if v_tipo = 'entrega' then
    v_endereco := jsonb_build_object(
      'rua',    left(btrim(coalesce(p->'endereco'->>'rua','')), 160),
      'bairro', left(btrim(coalesce(p->'endereco'->>'bairro','')), 80),
      'ref',    left(btrim(coalesce(p->'endereco'->>'ref','')), 160));
    if p_origem = 'site'
       and ((v_endereco->>'rua') = '' or (v_endereco->>'bairro') = '') then
      raise exception 'Informe o endereço de entrega';
    end if;
    if (v_endereco->>'rua') = '' then
      v_endereco := jsonb_build_object('rua','(endereço a confirmar)','bairro','','ref','');
    end if;
  end if;

  if jsonb_typeof(v_itens) <> 'array' or jsonb_array_length(v_itens) = 0 then
    raise exception 'Sacola vazia';
  end if;
  if jsonb_array_length(v_itens) > 50 then raise exception 'Muitos itens no pedido'; end if;

  -- itens: preço SEMPRE do servidor
  for linha in select * from jsonb_array_elements(v_itens) loop
    if jsonb_typeof(linha) <> 'object'
       or coalesce(linha->>'qtd','') !~ '^[0-9]{1,3}$' then
      raise exception 'Quantidade inválida';
    end if;
    v_qtd := (linha->>'qtd')::int;
    if v_qtd < 1 or v_qtd > 20 then raise exception 'Quantidade inválida'; end if;
    select * into it from public.itens where id = linha->>'item_id' and ativo;
    if not found then raise exception 'Item não disponível'; end if;
    if it.esgotado then raise exception 'Item esgotado: %', it.nome; end if;
    if not exists (select 1 from public.categorias c where c.id = it.categoria_id and c.ativa) then
      raise exception 'Item não disponível';
    end if;
    -- teto somado: mesmo item em várias linhas não passa de 20;
    -- pedido inteiro não passa de 100 unidades
    v_qtd_por_item := jsonb_set(v_qtd_por_item, array[it.id],
      to_jsonb(coalesce((v_qtd_por_item->>it.id)::int, 0) + v_qtd));
    if (v_qtd_por_item->>it.id)::int > 20 then
      raise exception 'Máximo de 20 por item: %', it.nome;
    end if;
    v_qtd_total := v_qtd_total + v_qtd;
    if v_qtd_total > 100 then raise exception 'Pedido grande demais — fale com a loja'; end if;

    v_unit := it.preco; v_opcoes_snap := '[]'::jsonb;
    if linha ? 'opcoes' and jsonb_typeof(linha->'opcoes') <> 'array' then
      raise exception 'Opção inválida';
    end if;
    for opc in select * from jsonb_array_elements(coalesce(linha->'opcoes','[]'::jsonb)) loop
      if not (it.grupos ? (opc->>'grupo')) then raise exception 'Opção inválida para %', it.nome; end if;
      select * into op from public.opcoes
       where grupo_id = opc->>'grupo' and id = opc->>'opcao' and ativa;
      if not found then raise exception 'Opção inválida'; end if;
      if exists (select 1 from jsonb_array_elements(v_opcoes_snap) e
                  where e->>'grupo' = op.grupo_id and e->>'opcao' = op.id) then
        raise exception 'Opção repetida para %', it.nome;
      end if;
      v_unit := v_unit + op.preco;
      v_opcoes_snap := v_opcoes_snap || jsonb_build_object(
        'grupo', op.grupo_id, 'opcao', op.id, 'nome', op.nome, 'preco', op.preco);
    end loop;
    -- obrigatórios / limites por grupo (manual de balcão pode lançar sem
    -- escolher o obrigatório — o dono sabe o que combinou; teto vale sempre)
    for gr in select * from public.grupos_opcoes where id in (select jsonb_array_elements_text(it.grupos)) loop
      declare n int := (select count(*) from jsonb_array_elements(v_opcoes_snap) e where e->>'grupo' = gr.id);
      begin
        if p_origem = 'site' and n < gr.min_escolhas then
          raise exception 'Escolha % em %', gr.min_escolhas, gr.nome;
        end if;
        if n > gr.max_escolhas then raise exception 'Máximo de % em %', gr.max_escolhas, gr.nome; end if;
      end;
    end loop;
    v_subtotal := v_subtotal + v_unit * v_qtd;
    v_linhas := v_linhas || jsonb_build_object('item_id', it.id, 'nome', it.nome,
      'qtd', v_qtd, 'unit', v_unit, 'opcoes', v_opcoes_snap,
      'obs', left(coalesce(linha->>'obs',''),140));
  end loop;

  if p_origem = 'site' and v_subtotal < cfg.pedido_minimo then
    raise exception 'Pedido mínimo de R$ %', cfg.pedido_minimo;
  end if;

  -- cupom (servidor decide; uso só conta em pedido criado; cancelar devolve)
  if v_cupom_cod is not null then
    select * into cp from public.cupons where codigo = v_cupom_cod and ativo for update;
    if not found then raise exception 'Cupom inválido ou expirado'; end if;
    if cp.validade is not null and cp.validade < (now() at time zone 'America/Belem')::date then
      raise exception 'Cupom inválido ou expirado';
    end if;
    if v_subtotal < cp.minimo then raise exception 'Cupom exige subtotal mínimo de R$ %', cp.minimo; end if;
    if cp.limite_usos > 0 and cp.usos >= cp.limite_usos then raise exception 'Cupom esgotado'; end if;
    if cp.tipo = 'entrega' and v_tipo = 'retirada' then
      raise exception 'Cupom de entrega grátis só vale para entrega';
    end if;
    if cp.limite_por_telefone > 0 then
      if v_fone = '' then raise exception 'Cupom exige telefone do cliente'; end if;
      if (select count(*) from public.pedidos
           where cupom_codigo = cp.codigo and cliente_fone = v_fone
             and status <> 'cancelado') >= cp.limite_por_telefone then
        raise exception 'Este cupom já foi usado neste telefone';
      end if;
    end if;
    if cp.tipo = 'percentual' then v_desconto := round(v_subtotal * least(cp.valor,100) / 100, 2);
    elsif cp.tipo = 'fixo' then v_desconto := least(cp.valor, v_subtotal);
    end if;
  end if;

  -- taxa de entrega
  v_taxa := case when v_tipo = 'retirada' then 0
                 when v_subtotal >= cfg.gratis_acima then 0
                 when cp.tipo = 'entrega' then 0
                 else cfg.taxa_entrega end;
  v_total := v_subtotal - v_desconto + v_taxa;

  if v_pag = 'dinheiro' and v_troco is not null and v_troco < v_total then
    raise exception 'Troco para valor menor que o total';
  end if;

  v_status := case when p_origem = 'manual' then 'confirmado' else 'recebido' end;
  insert into public.pedidos (status, tipo, cliente_nome, cliente_fone, endereco,
      prepedido_para, pagamento_forma, troco_para, pago_em, pago_por, cupom_codigo,
      subtotal, desconto, taxa, total, obs, origem, historico, idempotencia_key)
  values (v_status, v_tipo, v_nome, v_fone, v_endereco, v_pre,
      v_pag, case when v_pag='dinheiro' then v_troco end, null, null,
      v_cupom_cod, v_subtotal, v_desconto, v_taxa, v_total,
      left(coalesce(p->>'obs',''),300), p_origem,
      jsonb_build_array(jsonb_build_object('status', v_status, 'em', now(),
        'quem', case when p_origem='manual' then 'loja' else 'cliente' end)),
      nullif(v_idem_txt,'')::uuid)
  returning * into v_pedido;

  insert into public.pedido_itens (pedido_id, item_id, nome, qtd, unit, opcoes, obs)
  select v_pedido.id, l->>'item_id', l->>'nome', (l->>'qtd')::int,
         (l->>'unit')::numeric, l->'opcoes', coalesce(l->>'obs','')
    from jsonb_array_elements(v_linhas) l;

  if v_cupom_cod is not null then
    update public.cupons set usos = usos + 1 where codigo = v_cupom_cod;
  end if;

  return jsonb_build_object('id', v_pedido.id, 'num', v_pedido.num,
    'codigo', v_pedido.codigo_acompanhamento, 'status', v_pedido.status,
    'origem', v_pedido.origem, 'pago', false,
    'subtotal', v_subtotal, 'desconto', v_desconto, 'taxa', v_taxa, 'total', v_total);
end $$;

-- ---------- portas de entrada ----------
create or replace function public.criar_pedido(p jsonb)
returns jsonb language sql security definer set search_path = public as $$
  select public.criar_pedido_interno(p, 'site')
$$;

-- pedido manual do dono (balcão/telefone): origem 'manual', nasce confirmado,
-- ignora pausa/loja fechada/pedido mínimo/flood; preço continua do servidor
create or replace function public.dono_criar_pedido_manual(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.eh_dono() then raise exception 'Acesso restrito à loja'; end if;
  if not public.assinatura_ativa() then raise exception 'Assinatura vencida ou bloqueada'; end if;
  return public.criar_pedido_interno(p, 'manual');
end $$;

-- ---------- acompanhar / cancelar (cliente, pelo código secreto) ----------
create or replace function public.acompanhar_pedido(p_codigo text)
returns jsonb language sql security definer set search_path = public as $$
  select jsonb_build_object('num', num, 'status', status, 'tipo', tipo,
           'total', total, 'pagamento', pagamento_forma,
           'pago', pago_em is not null, 'pago_em', pago_em,
           'troco_para', troco_para, 'prepedido_para', prepedido_para,
           'criado_em', created_at, 'historico', historico,
           'itens', (select coalesce(jsonb_agg(jsonb_build_object(
                        'nome', nome, 'qtd', qtd, 'unit', unit, 'opcoes', opcoes, 'obs', obs)
                        order by id), '[]') from public.pedido_itens where pedido_id = pedidos.id))
    from public.pedidos where codigo_acompanhamento = p_codigo
$$;

create or replace function public.cancelar_pedido(p_codigo text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v public.pedidos%rowtype;
begin
  select * into v from public.pedidos where codigo_acompanhamento = p_codigo for update;
  if not found then raise exception 'Pedido não encontrado'; end if;
  if v.pago_em is not null then
    raise exception 'Pedido já pago — fale com a loja pra cancelar e estornar';
  end if;
  if v.status not in ('recebido','confirmado') then
    raise exception 'Pedido já em preparo — fale com a loja pra cancelar';
  end if;
  update public.pedidos set status='cancelado', updated_at=now(),
    historico = historico || jsonb_build_object('status','cancelado','em',now(),'quem','cliente')
   where id = v.id;
  if v.cupom_codigo is not null then
    update public.cupons set usos = greatest(usos-1,0) where codigo = v.cupom_codigo;
  end if;
  return jsonb_build_object('num', v.num, 'status', 'cancelado');
end $$;

-- ---------- dono: mudar status com trava de transição ----------
-- pronto + retirada = 'retirado' (mesmo status do front); pronto + entrega = 'saiu'.
-- Cancelar pelo dono devolve o uso do cupom (igual ao cancelamento do cliente).
create or replace function public.dono_mudar_status(p_id uuid, p_status text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v public.pedidos%rowtype; ok boolean;
begin
  if not public.eh_dono() then raise exception 'Acesso restrito à loja'; end if;
  if not public.assinatura_ativa() then raise exception 'Assinatura vencida ou bloqueada'; end if;
  select * into v from public.pedidos where id = p_id for update;
  if not found then raise exception 'Pedido não encontrado'; end if;
  -- 'saiu' -> 'cancelado' permitido pro dono (motoboy voltou/cliente sumiu);
  -- entregue/retirado/cancelado são finais.
  ok := case v.status
    when 'recebido'   then p_status in ('confirmado','cancelado')
    when 'confirmado' then p_status in ('preparo','cancelado')
    when 'preparo'    then p_status in ('pronto','cancelado')
    when 'pronto'     then p_status in (case when v.tipo='entrega' then 'saiu' else 'retirado' end,'cancelado')
    when 'saiu'       then p_status in ('entregue','cancelado')
    else false end;
  if not ok then raise exception 'Transição inválida: % -> %', v.status, coalesce(p_status,'(nulo)'); end if;
  if p_status = 'cancelado' and v.pago_em is not null then
    raise exception 'Pedido já pago — desmarque o pagamento/estorne antes de cancelar';
  end if;
  update public.pedidos set status=p_status, updated_at=now(),
    historico = historico || jsonb_build_object('status',p_status,'em',now(),'quem','loja')
   where id = p_id;
  if p_status = 'cancelado' and v.cupom_codigo is not null then
    update public.cupons set usos = greatest(usos-1,0) where codigo = v.cupom_codigo;
  end if;
  return jsonb_build_object('num', v.num, 'status', p_status);
end $$;

-- ---------- dono: marcar pago / desmarcar (única porta do pago_em) ----------
create or replace function public.dono_marcar_pago(p_id uuid, p_pago boolean default true)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v public.pedidos%rowtype; v_pago boolean := coalesce(p_pago, true);
begin
  if not public.eh_dono() then raise exception 'Acesso restrito à loja'; end if;
  if not public.assinatura_ativa() then raise exception 'Assinatura vencida ou bloqueada'; end if;
  select * into v from public.pedidos where id = p_id for update;
  if not found then raise exception 'Pedido não encontrado'; end if;
  if v_pago and v.status = 'cancelado' then
    raise exception 'Pedido cancelado não pode ser marcado como pago';
  end if;
  update public.pedidos
     set pago_em = case when v_pago then now() end,
         pago_por = case when v_pago then auth.uid() end,
         updated_at = now(),
         historico = historico || jsonb_build_object(
           'evento', case when v_pago then 'pago' else 'pagamento_desmarcado' end,
           'em', now(), 'quem', 'loja')
   where id = p_id
  returning * into v;
  return jsonb_build_object('num', v.num, 'pago', v.pago_em is not null, 'pago_em', v.pago_em);
end $$;

-- ---------- Edge Function checkout: rate por IP (service_role) ----------
-- A Edge valida Turnstile, chama isto (hash do IP) e só então criar_pedido.
-- Conta tentativas (não só pedidos criados): payload inválido também gasta.
create or replace function public.registrar_tentativa_checkout(
  p_ip_hash text, p_limite int default 20)
returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if p_ip_hash is null or char_length(p_ip_hash) < 16 or char_length(p_ip_hash) > 128 then
    raise exception 'Tentativa inválida';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('094:checkout-ip:' || p_ip_hash, 0));
  delete from public.checkout_tentativas
   where ip_hash = p_ip_hash and created_at < now() - interval '1 day';
  if (select count(*) from public.checkout_tentativas
       where ip_hash = p_ip_hash
         and created_at > now() - interval '1 hour') >= greatest(coalesce(p_limite,20),1) then
    return false;
  end if;
  insert into public.checkout_tentativas (ip_hash) values (p_ip_hash);
  return true;
end $$;

revoke all on function public.registrar_tentativa_checkout(text,int) from public, anon, authenticated;
revoke all on function public.renovar_assinatura(text,int) from public, anon, authenticated;
revoke all on function public.assinatura_em_carencia() from public, anon;
revoke all on function public.criar_pedido_interno(jsonb,text) from public, anon, authenticated;
revoke all on function public.criar_pedido(jsonb) from public;
revoke all on function public.dono_criar_pedido_manual(jsonb) from public;
revoke all on function public.acompanhar_pedido(text) from public;
revoke all on function public.cancelar_pedido(text) from public;
revoke all on function public.dono_mudar_status(uuid,text) from public;
revoke all on function public.dono_marcar_pago(uuid,boolean) from public;
revoke all on function public.eh_dono() from public;
revoke all on function public.assinatura_ativa() from public;
grant execute on function public.eh_dono() to anon, authenticated;
grant execute on function public.assinatura_ativa() to anon, authenticated;
grant execute on function public.assinatura_em_carencia() to authenticated;
-- criar_pedido: direto no anon SÓ enquanto checkout_via_edge=false.
-- Ligou a Edge (flag true), re-rodar o setup mantém o anon revogado.
do $$
declare v_edge boolean;
begin
  select ativo into v_edge from public.sistema_flags where chave = 'checkout_via_edge';
  if coalesce(v_edge, false) then
    revoke execute on function public.criar_pedido(jsonb) from anon, authenticated;
  else
    grant execute on function public.criar_pedido(jsonb) to anon, authenticated;
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.criar_pedido(jsonb) to service_role;
    grant execute on function public.registrar_tentativa_checkout(text,int) to service_role;
    grant execute on function public.renovar_assinatura(text,int) to service_role;
  end if;
end $$;
grant execute on function public.acompanhar_pedido(text) to anon, authenticated;
grant execute on function public.cancelar_pedido(text) to anon, authenticated;
grant execute on function public.dono_criar_pedido_manual(jsonb) to authenticated;
grant execute on function public.dono_mudar_status(uuid,text) to authenticated;
grant execute on function public.dono_marcar_pago(uuid,boolean) to authenticated;

-- realtime pro painel/sino do dono (RLS continua valendo: só dono+assinatura lê)
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables
                      where pubname = 'supabase_realtime'
                        and schemaname = 'public' and tablename = 'pedidos') then
    alter publication supabase_realtime add table public.pedidos;
  end if;
end $$;

-- ============================================================
-- LIGAR O CHECKOUT VIA EDGE FUNCTION (etapa de ligar o backend):
--   1. Deploy de backend/supabase/functions/checkout (Turnstile+IP).
--   2. update public.sistema_flags set ativo=true, updated_at=now()
--       where chave='checkout_via_edge';
--   3. revoke execute on function public.criar_pedido(jsonb)
--        from anon, authenticated;
--   4. No site: BACKEND_094.checkoutUrl = '<url da function>' e widget
--      Turnstile preenchendo BACKEND_094.turnstileToken.
-- Acompanhar/cancelar continuam no anon (exigem o código secreto).
-- ============================================================
-- Seed cardápio 094 (preços DEMONSTRAÇÃO atuais da vitrine; dono confirma antes de vender)
-- Tudo ON CONFLICT DO NOTHING: re-rodar o seed NUNCA sobrescreve preço/nome
-- que o dono já editou no painel (auditoria Claude P1-8).
insert into public.categorias (id,nome,ordem) values
 ('burgers','Burgers',0),
 ('hotdogs','Hot Dogs',1),
 ('shawarma','Shawarma',2),
 ('porcoes','Porções',3),
 ('combos','Combos',4),
 ('bebidas','Bebidas',5) on conflict (id) do nothing;
insert into public.itens (id,categoria_id,nome,preco,ordem,grupos) values
 ('kids','burgers','Hambúrguer Kids',12,0,'["pao", "adicionais", "retirar"]'),
 ('vegetariano','burgers','Vegetariano',14,1,'["pao", "adicionais", "retirar"]'),
 ('x-egg','burgers','X-Egg',16,2,'["ponto", "pao", "adicionais", "retirar"]'),
 ('x-salada','burgers','X-Salada',18,3,'["ponto", "pao", "adicionais", "retirar"]'),
 ('x-frango','burgers','X-Frango',18,4,'["ponto", "pao", "adicionais", "retirar"]'),
 ('bananinha','burgers','Bananinha',18,5,'["ponto", "pao", "adicionais", "retirar"]'),
 ('x-094','burgers','X-094',28,6,'["ponto", "pao", "adicionais", "retirar"]'),
 ('x-tudo','burgers','X-Tudo',30,7,'["ponto", "pao", "adicionais", "retirar"]'),
 ('hot-trad','hotdogs','Hot Dog Tradicional',10,8,'["adicionais", "retirar"]'),
 ('hot-esp','hotdogs','Hot Dog Especial',15,9,'["adicionais", "retirar"]'),
 ('hot-comp','hotdogs','Hot Dog Completo',20,10,'["adicionais", "retirar"]'),
 ('shawarma','shawarma','Shawarma de Frango',20,11,'["molho", "retirar"]'),
 ('batata','porcoes','Batata Frita',18,12,'["molho"]'),
 ('file','porcoes','Filé com Fritas',50,13,'["molho"]'),
 ('combo-salada','combos','Combo X-Salada',20,14,'["ponto", "bebidaCombo", "adicionais", "retirar"]'),
 ('combo-tudo','combos','Combo X-Tudo',29,15,'["ponto", "bebidaCombo", "adicionais", "retirar"]'),
 ('refri','bebidas','Refrigerante lata',6,16,'["saborRefri", "gelo"]'),
 ('suco','bebidas','Suco natural',10,17,'["gelo"]'),
 ('agua','bebidas','Água mineral',4,18,'["gelo"]') on conflict (id) do nothing;
insert into public.grupos_opcoes (id,nome,obrigatorio,min_escolhas,max_escolhas) values ('ponto','Ponto da carne',true,1,1) on conflict (id) do nothing;
insert into public.opcoes (grupo_id,id,nome,preco) values
 ('ponto','mal','Mal passado',0),
 ('ponto','ponto','Ao ponto',0),
 ('ponto','bem','Bem passado',0) on conflict (grupo_id,id) do nothing;
insert into public.grupos_opcoes (id,nome,obrigatorio,min_escolhas,max_escolhas) values ('pao','Tipo de pão',true,1,1) on conflict (id) do nothing;
insert into public.opcoes (grupo_id,id,nome,preco) values
 ('pao','brioche','Brioche',0),
 ('pao','gergelim','Gergelim',0),
 ('pao','australiano','Australiano',2) on conflict (grupo_id,id) do nothing;
insert into public.grupos_opcoes (id,nome,obrigatorio,min_escolhas,max_escolhas) values ('adicionais','Adicionais',false,0,5) on conflict (id) do nothing;
insert into public.opcoes (grupo_id,id,nome,preco) values
 ('adicionais','bacon','Bacon crocante',6),
 ('adicionais','cheddar','Cheddar extra',5),
 ('adicionais','ovo','Ovo frito',4),
 ('adicionais','catupiry','Catupiry',6),
 ('adicionais','carne','Hambúrguer extra',12),
 ('adicionais','batpalha','Batata palha',3) on conflict (grupo_id,id) do nothing;
insert into public.grupos_opcoes (id,nome,obrigatorio,min_escolhas,max_escolhas) values ('retirar','Retirar ingredientes',false,0,6) on conflict (id) do nothing;
insert into public.opcoes (grupo_id,id,nome,preco) values
 ('retirar','sem-cebola','Sem cebola',0),
 ('retirar','sem-alface','Sem alface',0),
 ('retirar','sem-tomate','Sem tomate',0),
 ('retirar','sem-molho','Sem molho',0),
 ('retirar','sem-picles','Sem picles',0) on conflict (grupo_id,id) do nothing;
insert into public.grupos_opcoes (id,nome,obrigatorio,min_escolhas,max_escolhas) values ('bebidaCombo','Bebida do combo',true,1,1) on conflict (id) do nothing;
insert into public.opcoes (grupo_id,id,nome,preco) values
 ('bebidaCombo','coca','Coca-Cola lata',0),
 ('bebidaCombo','guarana','Guaraná lata',0),
 ('bebidaCombo','suco','Suco natural',3),
 ('bebidaCombo','agua','Água mineral',0) on conflict (grupo_id,id) do nothing;
insert into public.grupos_opcoes (id,nome,obrigatorio,min_escolhas,max_escolhas) values ('molho','Molho extra',false,0,3) on conflict (id) do nothing;
insert into public.opcoes (grupo_id,id,nome,preco) values
 ('molho','alho','Molho de alho',3),
 ('molho','barbecue','Barbecue',3),
 ('molho','picante','Picante da casa',3),
 ('molho','cheddar-molho','Cheddar cremoso',5) on conflict (grupo_id,id) do nothing;
insert into public.grupos_opcoes (id,nome,obrigatorio,min_escolhas,max_escolhas) values ('saborRefri','Sabor',true,1,1) on conflict (id) do nothing;
insert into public.opcoes (grupo_id,id,nome,preco) values
 ('saborRefri','coca','Coca-Cola',0),
 ('saborRefri','guarana','Guaraná',0),
 ('saborRefri','laranja','Laranja',0),
 ('saborRefri','limao','Limão',0) on conflict (grupo_id,id) do nothing;
insert into public.grupos_opcoes (id,nome,obrigatorio,min_escolhas,max_escolhas) values ('gelo','Gelo e copo',false,0,2) on conflict (id) do nothing;
insert into public.opcoes (grupo_id,id,nome,preco) values
 ('gelo','gelo','Com gelo',0),
 ('gelo','copo','Copo descartável',0) on conflict (grupo_id,id) do nothing;
insert into public.cupons (codigo,tipo,valor,minimo,validade,limite_por_telefone) values
 ('BEMVINDO10','percentual',10,30,'2099-12-31',1), -- boas-vindas: 1x por telefone
 ('ENTREGA0','entrega',0,50,'2099-12-31',0)
on conflict (codigo) do nothing; -- cupons demo; dono revisa
