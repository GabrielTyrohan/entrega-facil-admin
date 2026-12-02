-- Vendedor consignado vende pelo preço da empresa.
--
-- O app só deixa o revendedor (Fase 9) escolher o preço, mas o servidor aceitava qualquer
-- valor e preco_unitario que chegasse na sincronização. Agora, nas entregas que não são de
-- revenda, o sincronizar_upload_vendedor recusa:
--   * item com preço que não é o da empresa (o atual ou um que valeu nos últimos 60 dias,
--     para quem ficou offline enquanto o preço mudou);
--   * entrega cujo valor não fecha com "preço da cesta + itens a mais - itens a menos"
--     (tolerância de R$ 1,00 por arredondamento).
-- O subtotal do item passa a ser calculado pelo banco (quantidade x preço).
-- Entregas antigas (antes de 02/12/2026) não são conferidas, para não travar a edição delas.

-- 1. Histórico de preços (o preço antigo e até quando valeu) ------------------------------------

create table if not exists public.historico_precos (
  id uuid primary key default gen_random_uuid(),
  tipo text not null check (tipo in ('item', 'cesta')),
  produto_id uuid not null,
  preco numeric not null,
  vigente_ate timestamptz not null default now()
);

create index if not exists historico_precos_produto_idx
  on public.historico_precos (produto_id, vigente_ate desc);

alter table public.historico_precos enable row level security;
revoke all on table public.historico_precos from public, anon, authenticated;
grant select on table public.historico_precos to service_role;

create or replace function public.fn_registrar_historico_preco()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_table_name = 'produtos_cadastrado' then
    if old.preco_unt is not null and new.preco_unt is distinct from old.preco_unt then
      insert into public.historico_precos (tipo, produto_id, preco) values ('item', old.id, old.preco_unt);
    end if;
  elsif tg_table_name = 'produtos' then
    if old.preco is not null and new.preco is distinct from old.preco then
      insert into public.historico_precos (tipo, produto_id, preco) values ('cesta', old.id, old.preco);
    end if;
  end if;
  return new;
end;
$$;

revoke all on function public.fn_registrar_historico_preco() from public, anon, authenticated;

drop trigger if exists trg_historico_preco on public.produtos_cadastrado;
create trigger trg_historico_preco
  after update of preco_unt on public.produtos_cadastrado
  for each row execute function public.fn_registrar_historico_preco();

drop trigger if exists trg_historico_preco on public.produtos;
create trigger trg_historico_preco
  after update of preco on public.produtos
  for each row execute function public.fn_registrar_historico_preco();

-- 2. O preço é um preço da empresa? (atual ou dos últimos 60 dias) ----------------------------

create or replace function public.preco_empresa_permitido(
  p_tipo text, p_produto_id uuid, p_preco numeric, p_tolerancia numeric default 0.005
)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select p_preco is not null and (
    exists (
      select 1 from public.produtos_cadastrado pc
      where p_tipo = 'item' and pc.id = p_produto_id and abs(pc.preco_unt - p_preco) <= p_tolerancia
    )
    or exists (
      select 1 from public.produtos p
      where p_tipo = 'cesta' and p.id = p_produto_id and abs(p.preco - p_preco) <= p_tolerancia
    )
    or exists (
      select 1 from public.historico_precos h
      where h.tipo = p_tipo and h.produto_id = p_produto_id
        and h.vigente_ate >= now() - interval '60 days'
        and abs(h.preco - p_preco) <= p_tolerancia
    )
  );
$$;

revoke all on function public.preco_empresa_permitido(text, uuid, numeric, numeric) from public, anon, authenticated;
grant execute on function public.preco_empresa_permitido(text, uuid, numeric, numeric) to service_role;

-- 3. Sincronização do vendedor com a conferência de preço ---------------------------------------

create or replace function public.sincronizar_upload_vendedor(
  p_vendedor_id uuid,
  p_clientes jsonb default null,
  p_entregas jsonb default null,
  p_pagamentos jsonb default null,
  p_itens jsonb default null,
  p_deltas jsonb default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  v_admin_id uuid;
  v_invalidos integer;
  v_delta jsonb;
  v_produto_id uuid;
  v_qtd integer;
  v_estoque jsonb := '[]'::jsonb;
  v_pag_ids jsonb := '[]'::jsonb;
  v_item_ids jsonb := '[]'::jsonb;
  v_entregas_itens uuid[];
  v_entregas_conferir uuid[];
  v_errado record;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Uso exclusivo do servidor' using errcode = '42501';
  end if;

  select v.administrador_id into v_admin_id
  from public.vendedores v
  where v.id = p_vendedor_id and v.ativo = true;

  if v_admin_id is null then
    raise exception 'Vendedor não encontrado ou inativo' using errcode = 'P0002';
  end if;

  if p_clientes is not null and jsonb_array_length(p_clientes) = 0 then p_clientes := null; end if;
  if p_entregas is not null and jsonb_array_length(p_entregas) = 0 then p_entregas := null; end if;
  if p_pagamentos is not null and jsonb_array_length(p_pagamentos) = 0 then p_pagamentos := null; end if;
  if p_itens is not null and jsonb_array_length(p_itens) = 0 then p_itens := null; end if;
  if p_deltas is not null and jsonb_array_length(p_deltas) = 0 then p_deltas := null; end if;

  if p_clientes is not null or p_entregas is not null then
    perform public.sync_periodico(p_vendedor_id, p_clientes, null, p_entregas);
  end if;

  if p_pagamentos is not null then
    select count(*) into v_invalidos
    from jsonb_array_elements(p_pagamentos) p
    where nullif(p->>'id', '') is null
       or not exists (
         select 1 from public.entregas e
         where e.id = nullif(p->>'entrega_id', '')::uuid
           and e.vendedor_id = p_vendedor_id
       );

    if v_invalidos > 0 then
      raise exception 'Um ou mais pagamentos não pertencem ao vendedor autenticado' using errcode = '42501';
    end if;

    insert into public.pagamentos (
      id, local_id, entrega_id, forma_pagamento, valor, data_pagamento, created_at, updated_at
    )
    select
      (p->>'id')::uuid,
      nullif(p->>'local_id', '')::uuid,
      (p->>'entrega_id')::uuid,
      coalesce(nullif(p->>'forma_pagamento', ''), 'dinheiro'),
      coalesce((p->>'valor')::numeric, 0),
      coalesce(nullif(p->>'data_pagamento', '')::timestamptz, now()),
      coalesce(nullif(p->>'created_at', '')::timestamptz, now()),
      coalesce(nullif(p->>'updated_at', '')::timestamptz, now())
    from jsonb_array_elements(p_pagamentos) p
    on conflict (id) do update set
      local_id        = coalesce(excluded.local_id, pagamentos.local_id),
      entrega_id      = excluded.entrega_id,
      forma_pagamento = excluded.forma_pagamento,
      valor           = excluded.valor,
      data_pagamento  = excluded.data_pagamento,
      updated_at      = excluded.updated_at
    where exists (
      select 1 from public.entregas e
      where e.id = pagamentos.entrega_id and e.vendedor_id = p_vendedor_id
    );

    -- Fase 8: o crédito da troca é tentado de novo depois dos pagamentos
    -- (o pagamento da entrega devolvida pode chegar no mesmo envio)
    perform public.aplicar_credito_entregas(
      p_vendedor_id,
      array(
        select e.id from public.entregas e
        where e.vendedor_id = p_vendedor_id
          and e.credito_aplicado > e.credito_movido
          and e.status_entrega is distinct from 'devolução'
      )
    );

    select coalesce(jsonb_agg(p->'id'), '[]'::jsonb) into v_pag_ids
    from jsonb_array_elements(p_pagamentos) p;
  end if;

  if p_itens is not null then
    select count(*) into v_invalidos
    from jsonb_array_elements(p_itens) i
    where nullif(i->>'id', '') is null
       or not exists (
         select 1 from public.entregas e
         where e.id = nullif(i->>'entrega_id', '')::uuid
           and e.vendedor_id = p_vendedor_id
       )
       or (
         nullif(i->>'produto_cadastrado_id', '') is not null
         and not exists (
           select 1 from public.produtos_cadastrado pc
           where pc.id = (i->>'produto_cadastrado_id')::uuid
             and pc.administrador_id = v_admin_id
         )
       );

    if v_invalidos > 0 then
      raise exception 'Um ou mais itens não pertencem ao vendedor autenticado' using errcode = '42501';
    end if;

    -- Consignado: item novo ou com preço alterado precisa ter o preço da empresa.
    select pc.produto_nome, coalesce((i->>'preco_unitario')::numeric, 0) as preco
      into v_errado
    from jsonb_array_elements(p_itens) i
    join public.entregas e on e.id = (i->>'entrega_id')::uuid
    join public.produtos_cadastrado pc on pc.id = nullif(i->>'produto_cadastrado_id', '')::uuid
    left join public.itens_entrega ie on ie.id = (i->>'id')::uuid
    where not coalesce(e.revenda, false)
      and e.created_at >= timestamptz '2026-12-02 00:00:00-03'
      and coalesce((i->>'quantidade')::numeric, 1) > 0
      and (ie.id is null or ie.preco_unitario is distinct from coalesce((i->>'preco_unitario')::numeric, 0))
      and not public.preco_empresa_permitido('item', pc.id, coalesce((i->>'preco_unitario')::numeric, 0))
    limit 1;

    if found then
      raise exception 'O preço de "%" (R$ %) não é o preço da empresa. Sincronize o app para baixar os preços atuais e refaça a entrega.',
        v_errado.produto_nome, replace(to_char(v_errado.preco, 'FM999999990.00'), '.', ',')
        using errcode = '22023';
    end if;

    insert into public.itens_entrega (
      id, entrega_id, produto_cadastrado_id, quantidade, preco_unitario, subtotal, created_at, updated_at
    )
    select
      (i->>'id')::uuid,
      (i->>'entrega_id')::uuid,
      nullif(i->>'produto_cadastrado_id', '')::uuid,
      coalesce((i->>'quantidade')::numeric, 1),
      coalesce((i->>'preco_unitario')::numeric, 0),
      round(coalesce((i->>'preco_unitario')::numeric, 0) * coalesce((i->>'quantidade')::numeric, 1), 2),
      coalesce(nullif(i->>'created_at', '')::timestamptz, now()),
      coalesce(nullif(i->>'updated_at', '')::timestamptz, now())
    from jsonb_array_elements(p_itens) i
    on conflict (id) do update set
      entrega_id            = excluded.entrega_id,
      produto_cadastrado_id = excluded.produto_cadastrado_id,
      quantidade            = excluded.quantidade,
      preco_unitario        = excluded.preco_unitario,
      subtotal              = excluded.subtotal,
      updated_at            = excluded.updated_at
    where exists (
      select 1 from public.entregas e
      where e.id = itens_entrega.entrega_id and e.vendedor_id = p_vendedor_id
    );

    -- Edição de itens: quantidade 0 = item retirado da entrega
    delete from public.itens_entrega ie
    using jsonb_array_elements(p_itens) i
    where ie.id = (i->>'id')::uuid
      and ie.quantidade <= 0
      and exists (select 1 from public.entregas e where e.id = ie.entrega_id and e.vendedor_id = p_vendedor_id);

    select array_agg(distinct (i->>'entrega_id')::uuid) into v_entregas_itens
    from jsonb_array_elements(p_itens) i;

    perform public.reconciliar_estoque_entregas(p_vendedor_id, v_entregas_itens);

    select coalesce(jsonb_agg(i->'id'), '[]'::jsonb) into v_item_ids
    from jsonb_array_elements(p_itens) i;
  end if;

  -- Consignado: o valor da entrega tem que fechar com o preço da cesta da empresa
  -- mais os itens a mais e menos os itens tirados. Confere as entregas que vieram com
  -- itens neste envio e as entregas de cesta sem composição (que nunca mandam itens).
  -- A entrega de cesta com composição é conferida quando os itens dela chegam.
  v_entregas_conferir := array(
    select x from unnest(coalesce(v_entregas_itens, '{}'::uuid[])) x
    union
    select (en->>'id')::uuid
    from jsonb_array_elements(coalesce(p_entregas, '[]'::jsonb)) en
    join public.entregas e on e.id = nullif(en->>'id', '')::uuid
    where not exists (select 1 from public.produtos_na_cesta pnc where pnc.cesta_id = e.produto_id)
  );

  if cardinality(v_entregas_conferir) > 0 then
    select e.id, p.nome, e.valor, c.preco_cesta
      into v_errado
    from public.entregas e
    join public.produtos p on p.id = e.produto_id
    cross join lateral (
      select e.valor
        - coalesce((select sum(ie.quantidade * ie.preco_unitario)
                    from public.itens_entrega ie where ie.entrega_id = e.id), 0)
        + coalesce((select sum(pnc.quantidade * coalesce(
                      (select ie.preco_unitario from public.itens_entrega ie
                       where ie.entrega_id = e.id and ie.produto_cadastrado_id = pnc.produto_cadastrado_id
                       limit 1),
                      pc.preco_unt))
                    from public.produtos_na_cesta pnc
                    join public.produtos_cadastrado pc on pc.id = pnc.produto_cadastrado_id
                    where pnc.cesta_id = e.produto_id), 0) as preco_cesta
    ) c
    where e.id = any(v_entregas_conferir)
      and e.vendedor_id = p_vendedor_id
      and not coalesce(e.revenda, false)
      and e.status_entrega is distinct from 'devolução'
      and e.created_at >= timestamptz '2026-12-02 00:00:00-03'
      and not public.preco_empresa_permitido('cesta', e.produto_id, c.preco_cesta, 1.00)
    limit 1;

    if found then
      raise exception 'O valor da entrega de "%" (R$ %) não confere com o preço da empresa. Sincronize o app para baixar os preços atuais e refaça a entrega.',
        v_errado.nome, replace(to_char(v_errado.valor, 'FM999999990.00'), '.', ',')
        using errcode = '22023';
    end if;
  end if;

  -- Deltas do app (versões antigas): o estoque agora é calculado pelo
  -- banco; só confirmamos com a quantidade atual para o app limpar a fila.
  if p_deltas is not null then
    for v_delta in select value from jsonb_array_elements(p_deltas)
    loop
      begin
        v_produto_id := (v_delta->>'produto_id')::uuid;
      exception when others then
        raise exception 'Delta de estoque inválido' using errcode = '22023';
      end;

      select coalesce(
        (select ev.quantidade_disponivel from public.estoque_vendedor ev
          where ev.vendedor_id = p_vendedor_id and ev.produto_id = v_produto_id),
        (select ei.quantidade from public.estoque_vendedor_itens ei
          where ei.vendedor_id = p_vendedor_id and ei.produto_cadastrado_id = v_produto_id),
        0) into v_qtd;

      v_estoque := v_estoque || jsonb_build_array(jsonb_build_object(
        'produto_id', v_produto_id, 'quantidade_final', v_qtd, 'sucesso', true,
        'mensagem', 'Estoque calculado pelo servidor'));
    end loop;
  end if;

  return jsonb_build_object(
    'success', true,
    'baseSincronizada', (p_clientes is not null or p_entregas is not null),
    'pagamentosSincronizados', v_pag_ids,
    'itensSincronizados', v_item_ids,
    'estoqueResultados', v_estoque
  );
end;
$function$;

revoke all on function public.sincronizar_upload_vendedor(uuid, jsonb, jsonb, jsonb, jsonb, jsonb) from public, anon, authenticated;
grant execute on function public.sincronizar_upload_vendedor(uuid, jsonb, jsonb, jsonb, jsonb, jsonb) to service_role;
