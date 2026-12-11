-- Login do vendedor: mesmo nome e senha, com o celular como segunda chave.
-- A exigência de aparelho liberado nasce DESLIGADA (config_login_vendedor.exigir_aparelho).
-- O limite de tentativas vale só para aparelhos ainda não liberados.

create table if not exists public.vendedor_aparelhos (
  id uuid primary key default gen_random_uuid(),
  vendedor_id uuid not null references public.vendedores(id) on delete cascade,
  device_hash text not null,
  status text not null default 'pendente' check (status in ('pendente', 'liberado', 'bloqueado')),
  app_version text,
  criado_em timestamptz not null default now(),
  ultimo_acesso_em timestamptz not null default now(),
  decidido_em timestamptz,
  decidido_por uuid,
  unique (vendedor_id, device_hash)
);

create table if not exists public.vendedor_login_erros (
  id bigint generated always as identity primary key,
  vendedor_id uuid not null references public.vendedores(id) on delete cascade,
  criado_em timestamptz not null default now()
);
create index if not exists idx_vendedor_login_erros on public.vendedor_login_erros (vendedor_id, criado_em);

create table if not exists public.config_login_vendedor (
  id boolean primary key default true check (id),
  exigir_aparelho boolean not null default false
);
insert into public.config_login_vendedor (id) values (true) on conflict (id) do nothing;

-- Acesso só pelas funções abaixo.
alter table public.vendedor_aparelhos enable row level security;
alter table public.vendedor_login_erros enable row level security;
alter table public.config_login_vendedor enable row level security;
revoke all on public.vendedor_aparelhos, public.vendedor_login_erros, public.config_login_vendedor from anon, authenticated;

-- O celular que cada vendedor usou por último já entra liberado.
insert into public.vendedor_aparelhos (vendedor_id, device_hash, status, app_version, criado_em, ultimo_acesso_em, decidido_em)
select distinct on (s.vendedor_id)
  s.vendedor_id, s.device_id_hash, 'liberado', s.app_version, s.criado_em, coalesce(s.ultimo_uso_em, s.criado_em), now()
from public.vendedor_sessoes s
where s.device_id_hash is not null and s.revogado_em is null
order by s.vendedor_id, coalesce(s.ultimo_uso_em, s.criado_em) desc
on conflict (vendedor_id, device_hash) do nothing;

-- Quem é o vendedor desse nome. % e _ digitados valem como texto, não como curinga.
create or replace function public.fn_vendedor_login_id(p_nome text)
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select v.id
  from public.vendedores v
  where v.ativo = true
    and coalesce(trim(p_nome), '') <> ''
    and (
      lower(v.nome) like replace(replace(replace(lower(trim(p_nome)), '\', '\\'), '%', '\%'), '_', '\_') || '%'
      or lower(trim(v.nome)) = lower(trim(p_nome))
    )
  order by (lower(v.nome) like replace(replace(replace(lower(trim(p_nome)), '\', '\\'), '%', '\%'), '_', '\_') || '%') desc, v.nome
  limit 1
$$;
revoke all on function public.fn_vendedor_login_id(text) from public, anon, authenticated;
grant execute on function public.fn_vendedor_login_id(text) to service_role;

create or replace function public.validar_login_vendedor(p_nome text, p_senha text)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_vendedor public.vendedores%rowtype;
begin
  select * into v_vendedor from public.vendedores where id = public.fn_vendedor_login_id(p_nome);

  if not found then
    return jsonb_build_object('success', false, 'message', 'Usuário ou senha inválidos');
  end if;

  if v_vendedor.senha_hash is null or v_vendedor.senha_hash = '' then
    return jsonb_build_object('success', false, 'message', 'Senha não configurada. Entre em contato com o administrador.');
  end if;

  if v_vendedor.senha_hash is distinct from extensions.crypt(p_senha, v_vendedor.senha_hash) then
    return jsonb_build_object('success', false, 'message', 'Usuário ou senha inválidos');
  end if;

  return jsonb_build_object(
    'success', true,
    'vendedor', jsonb_build_object(
      'id', v_vendedor.id,
      'administrador_id', v_vendedor.administrador_id,
      'nome', v_vendedor.nome,
      'email', v_vendedor.email,
      'telefone', v_vendedor.telefone,
      'percentual_minimo', v_vendedor.percentual_minimo,
      'sobrenome', null,
      'endereco', v_vendedor.endereco,
      'data_inicio', v_vendedor.data_inicio,
      'tipo_vinculo', v_vendedor.tipo_vinculo,
      'contrato', v_vendedor.contrato,
      'contrato_arquivo_url', v_vendedor.contrato_arquivo_url,
      'status', v_vendedor.status,
      'tipo_cobranca', v_vendedor.tipo_cobranca,
      'valor_assinatura', v_vendedor.valor_assinatura,
      'status_pagamento_vendedor', v_vendedor.status_pagamento_vendedor,
      'data_vencimento_vendedor', v_vendedor.data_vencimento_vendedor,
      'assinatura_ativa', v_vendedor.assinatura_ativa,
      'nome_empresa', v_vendedor.nome_empresa,
      'dia_fechamento', v_vendedor.dia_fechamento,
      'bloqueado', v_vendedor.bloqueado
    )
  );
end;
$$;
revoke all on function public.validar_login_vendedor(text, text) from public, anon, authenticated;
grant execute on function public.validar_login_vendedor(text, text) to service_role;

-- Usada só pela Edge Function login-vendedor-seguro. Devolve o status HTTP junto.
create or replace function public.login_vendedor_aparelho(
  p_nome text,
  p_senha text,
  p_device_hash text default null,
  p_app_version text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
  v_device text := nullif(trim(p_device_hash), '');
  v_status text;
  v_exigir boolean;
  v_libera boolean;
  v_res jsonb;
begin
  if auth.role() is distinct from 'service_role' then
    raise exception 'Sem permissão' using errcode = '42501';
  end if;

  v_id := public.fn_vendedor_login_id(p_nome);
  if v_id is null then
    return jsonb_build_object('success', false, 'http', 401, 'message', 'Usuário ou senha inválidos');
  end if;

  -- Uma tentativa por vez por vendedor, para o limite não ser furado em paralelo.
  perform pg_advisory_xact_lock(hashtextextended('login_vendedor:' || v_id::text, 0));

  select status into v_status from public.vendedor_aparelhos
  where vendedor_id = v_id and device_hash = v_device;

  if v_status is distinct from 'liberado' and (
    (select count(*) from public.vendedor_login_erros
      where vendedor_id = v_id and criado_em > now() - interval '15 minutes') >= 5
    or (select count(*) from public.vendedor_login_erros
      where vendedor_id = v_id and criado_em > now() - interval '24 hours') >= 20
  ) then
    return jsonb_build_object('success', false, 'http', 429,
      'message', 'Muitas tentativas com a senha errada. Espere 15 minutos ou fale com o escritório.');
  end if;

  v_res := public.validar_login_vendedor(p_nome, p_senha);

  if not coalesce((v_res ->> 'success')::boolean, false) then
    if v_status is distinct from 'liberado' then
      insert into public.vendedor_login_erros (vendedor_id) values (v_id);
    end if;
    return jsonb_build_object('success', false, 'http', 401, 'message', v_res ->> 'message');
  end if;

  select coalesce(bool_or(exigir_aparelho), false) into v_exigir from public.config_login_vendedor;

  if v_status = 'bloqueado' then
    return jsonb_build_object('success', false, 'http', 403,
      'message', 'Este celular foi bloqueado. Fale com o escritório.');
  end if;

  if v_device is null then
    if v_exigir then
      return jsonb_build_object('success', false, 'http', 403,
        'message', 'Não foi possível identificar este celular. Atualize o aplicativo.');
    end if;
  elsif v_status = 'liberado' then
    update public.vendedor_aparelhos
    set ultimo_acesso_em = now(), app_version = coalesce(p_app_version, app_version)
    where vendedor_id = v_id and device_hash = v_device;
  else
    -- Libera sozinho enquanto a exigência está desligada, ou se é o primeiro celular do vendedor.
    v_libera := not v_exigir
      or not exists (select 1 from public.vendedor_aparelhos where vendedor_id = v_id);

    insert into public.vendedor_aparelhos (vendedor_id, device_hash, status, app_version)
    values (v_id, v_device, case when v_libera then 'liberado' else 'pendente' end, p_app_version)
    on conflict (vendedor_id, device_hash) do update
    set status = excluded.status,
        ultimo_acesso_em = now(),
        app_version = coalesce(excluded.app_version, public.vendedor_aparelhos.app_version);

    if not v_libera then
      return jsonb_build_object('success', false, 'http', 403,
        'message', 'Este celular ainda não foi liberado. Peça ao escritório para liberar e tente de novo.');
    end if;
  end if;

  delete from public.vendedor_login_erros
  where vendedor_id = v_id and criado_em < now() - interval '7 days';

  return jsonb_build_object('success', true, 'http', 200, 'vendedor', v_res -> 'vendedor');
end;
$$;
revoke all on function public.login_vendedor_aparelho(text, text, text, text) from public, anon, authenticated;
grant execute on function public.login_vendedor_aparelho(text, text, text, text) to service_role;

create or replace function public.listar_aparelhos_vendedor(p_vendedor_id uuid default null)
returns table (
  id uuid,
  vendedor_id uuid,
  vendedor_nome text,
  status text,
  app_version text,
  criado_em timestamptz,
  ultimo_acesso_em timestamptz
)
language plpgsql
stable
security definer
set search_path = public
as $$
#variable_conflict use_column
declare
  v_admin uuid;
  v_total boolean := auth.role() = 'service_role' or public.is_super_admin();
begin
  if not v_total then
    if auth.uid() is null or not public.can_manage_vendedores() then
      raise exception 'Sem permissão para ver os celulares dos vendedores' using errcode = '42501';
    end if;
    v_admin := public.get_user_admin_id();
  end if;

  return query
  select a.id, a.vendedor_id, v.nome::text, a.status, a.app_version, a.criado_em, a.ultimo_acesso_em
  from public.vendedor_aparelhos a
  join public.vendedores v on v.id = a.vendedor_id
  where (v_total or v.administrador_id = v_admin)
    and (p_vendedor_id is null or a.vendedor_id = p_vendedor_id)
  order by (a.status = 'pendente') desc, a.ultimo_acesso_em desc;
end;
$$;
revoke all on function public.listar_aparelhos_vendedor(uuid) from public, anon;
grant execute on function public.listar_aparelhos_vendedor(uuid) to authenticated, service_role;

create or replace function public.decidir_aparelho_vendedor(p_aparelho_id uuid, p_liberar boolean)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_admin uuid;
  v_total boolean := auth.role() = 'service_role' or public.is_super_admin();
  v_ap public.vendedor_aparelhos%rowtype;
  v_status text;
begin
  if not v_total then
    if auth.uid() is null or not public.can_manage_vendedores() then
      raise exception 'Sem permissão para liberar ou bloquear celulares' using errcode = '42501';
    end if;
    v_admin := public.get_user_admin_id();
  end if;

  if p_liberar is null then
    raise exception 'Escolha liberar ou bloquear' using errcode = '22023';
  end if;

  select a.* into v_ap
  from public.vendedor_aparelhos a
  join public.vendedores v on v.id = a.vendedor_id
  where a.id = p_aparelho_id and (v_total or v.administrador_id = v_admin)
  for update of a;

  if not found then
    raise exception 'Celular não encontrado' using errcode = 'P0002';
  end if;

  v_status := case when p_liberar then 'liberado' else 'bloqueado' end;

  update public.vendedor_aparelhos
  set status = v_status, decidido_em = now(), decidido_por = auth.uid()
  where id = v_ap.id;

  if p_liberar then
    delete from public.vendedor_login_erros where vendedor_id = v_ap.vendedor_id;
  else
    update public.vendedor_sessoes set revogado_em = now()
    where vendedor_id = v_ap.vendedor_id and device_id_hash = v_ap.device_hash and revogado_em is null;
  end if;

  return jsonb_build_object('success', true, 'status', v_status);
end;
$$;
revoke all on function public.decidir_aparelho_vendedor(uuid, boolean) from public, anon;
grant execute on function public.decidir_aparelho_vendedor(uuid, boolean) to authenticated, service_role;

-- Trocar a senha desconecta quem estava logado e zera os erros.
create or replace function public.fn_vendedor_senha_trocada()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.vendedor_sessoes set revogado_em = now()
  where vendedor_id = new.id and revogado_em is null;
  delete from public.vendedor_login_erros where vendedor_id = new.id;
  return new;
end;
$$;
revoke all on function public.fn_vendedor_senha_trocada() from public, anon, authenticated;

drop trigger if exists trg_vendedor_senha_trocada on public.vendedores;
create trigger trg_vendedor_senha_trocada
after update of senha_hash on public.vendedores
for each row
when (old.senha_hash is distinct from new.senha_hash)
execute function public.fn_vendedor_senha_trocada();

-- Registra quem liberou ou bloqueou.
drop trigger if exists trg_auditoria_operacao on public.vendedor_aparelhos;
create trigger trg_auditoria_operacao
after update on public.vendedor_aparelhos
for each row
when (old.status is distinct from new.status)
execute function public.fn_auditar_operacao_negocio();
