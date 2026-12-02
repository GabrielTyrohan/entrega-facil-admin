-- Painel do dono: compra parcelada do revendedor conta só o que já foi pago.
--
-- Antes, a venda PJ entrava inteira (valor_total) no faturamento atual, na receita mensal e no Top
-- revendedores na data da venda, mesmo parcelada e sem nada pago. Agora, quando a venda PJ é de um
-- revendedor e tem mais de 1 parcela, entra cada pagamento lançado, na data do pagamento. Venda à vista
-- e venda PJ de outros clientes continuam como antes (valor total na data da venda). O que falta pagar
-- continua no card "Valores em falta" e na tela da venda PJ.

-- 1. Lançamentos de venda PJ que contam no painel -----------------------------------------------

create or replace function public.lancamentos_venda_pj(p_admin_id uuid)
returns table(venda_id uuid, vendedor_id uuid, data date, valor numeric, criada_em date)
language sql
stable
security definer
set search_path = public
as $$
  with vendas as (
    select va.id, va.vendedor_id, va.valor_total, va.created_at::date as criada_em,
           (coalesce(va.parcelas, 1) > 1 and v.modelo_venda = 'revendedor') as parcelada_revendedor
    from public.vendas_atacado va
    left join public.vendedores v on v.id = va.vendedor_id
    where va.administrador_id = p_admin_id
  )
  -- venda comum: valor total na data da venda
  select id, vendedor_id, criada_em, valor_total, criada_em
  from vendas where not parcelada_revendedor
  union all
  -- parcelada do revendedor: a venda entra com 0 na data dela (para contar a compra) ...
  select id, vendedor_id, criada_em, 0, criada_em
  from vendas where parcelada_revendedor
  union all
  -- ... e cada pagamento entra na data em que foi pago
  select vd.id, vd.vendedor_id, pg.data_pagamento, pg.valor, vd.criada_em
  from vendas vd
  join public.vendas_atacado_pagamentos pg on pg.venda_id = vd.id
  where vd.parcelada_revendedor;
$$;

revoke all on function public.lancamentos_venda_pj(uuid) from public, anon, authenticated;
grant execute on function public.lancamentos_venda_pj(uuid) to service_role;

-- 2. Faturamento atual e anterior ---------------------------------------------------------------

create or replace function public.get_dashboard_core_por_periodo(p_admin_id uuid)
returns table(faturamento_atual numeric, faturamento_anterior numeric, entregas_atual bigint, entregas_anterior bigint, periodo_inicio date, periodo_fim date)
language sql
stable
security definer
set search_path = public
as $function$
  WITH autorizado AS (
    SELECT public.is_super_admin() OR p_admin_id = public.get_user_admin_id() AS ok
  ),
  periodos AS (
    SELECT
      vendedor_id,
      periodo_inicio                                AS p_ini,
      periodo_fim                                   AS p_fim,
      (periodo_inicio - INTERVAL '1 month')::date   AS p_ant_ini,
      (periodo_inicio - INTERVAL '1 day')::date     AS p_ant_fim
    FROM public.v_periodos_ativos
    WHERE administrador_id = p_admin_id
      AND (SELECT ok FROM autorizado)
  ),
  fat_entregas AS (
    SELECT
      SUM(CASE WHEN e.data_entrega BETWEEN p.p_ini     AND p.p_fim     THEN e.valor ELSE 0 END) AS atual,
      SUM(CASE WHEN e.data_entrega BETWEEN p.p_ant_ini AND p.p_ant_fim THEN e.valor ELSE 0 END) AS anterior,
      COUNT(CASE WHEN e.data_entrega BETWEEN p.p_ini     AND p.p_fim     THEN 1 END)             AS qtd_atual,
      COUNT(CASE WHEN e.data_entrega BETWEEN p.p_ant_ini AND p.p_ant_fim THEN 1 END)             AS qtd_anterior
    FROM periodos p
    LEFT JOIN public.entregas e ON e.vendedor_id = p.vendedor_id AND NOT e.revenda
  ),
  fat_atacado AS (
    SELECT
      SUM(CASE WHEN l.data BETWEEN p.p_ini     AND p.p_fim     THEN l.valor ELSE 0 END) AS atual,
      SUM(CASE WHEN l.data BETWEEN p.p_ant_ini AND p.p_ant_fim THEN l.valor ELSE 0 END) AS anterior,
      COUNT(DISTINCT CASE WHEN l.criada_em BETWEEN p.p_ini     AND p.p_fim     THEN l.venda_id END) AS qtd_atual,
      COUNT(DISTINCT CASE WHEN l.criada_em BETWEEN p.p_ant_ini AND p.p_ant_fim THEN l.venda_id END) AS qtd_anterior
    FROM periodos p
    LEFT JOIN public.lancamentos_venda_pj(p_admin_id) l ON l.vendedor_id = p.vendedor_id
  ),
  datas AS (
    SELECT MIN(p_ini) AS periodo_inicio, MAX(p_fim) AS periodo_fim
    FROM periodos
  )
  SELECT
    COALESCE(fe.atual,    0) + COALESCE(fa.atual,    0),
    COALESCE(fe.anterior, 0) + COALESCE(fa.anterior, 0),
    COALESCE(fe.qtd_atual,    0) + COALESCE(fa.qtd_atual,    0),
    COALESCE(fe.qtd_anterior, 0) + COALESCE(fa.qtd_anterior, 0),
    d.periodo_inicio,
    d.periodo_fim
  FROM fat_entregas fe
  CROSS JOIN fat_atacado fa
  CROSS JOIN datas d;
$function$;

revoke all on function public.get_dashboard_core_por_periodo(uuid) from public, anon;
grant execute on function public.get_dashboard_core_por_periodo(uuid) to authenticated, service_role;

-- 3. Receita mensal (12 meses) -------------------------------------------------------------------

create or replace function public.get_faturamento_12_periodos_por_admin(p_admin_id uuid)
returns table(periodo_inicio date, periodo_fim date, label text, valor numeric)
language plpgsql
stable
security definer
set search_path = public
as $function$
begin
  if not (public.is_super_admin() or p_admin_id = public.get_user_admin_id()) then
    raise exception 'Acesso negado ao tenant solicitado' using errcode = '42501';
  end if;

  return query
  with
  meses as (
    select
      date_trunc('month', current_date - (n || ' months')::interval)::date as m_ini,
      (date_trunc('month', current_date - (n || ' months')::interval) + interval '1 month' - interval '1 day')::date as m_fim
    from generate_series(0, 11) as n
  ),
  vends as (
    select id from public.vendedores
    where administrador_id = p_admin_id and ativo = true
  ),
  fat_e as (
    select
      m.m_ini as periodo_inicio,
      coalesce(sum(pg.valor), 0) as total
    from meses m
    left join public.pagamentos pg on pg.data_pagamento::date between m.m_ini and m.m_fim
    left join public.entregas ent on ent.id = pg.entrega_id
    where (ent.vendedor_id in (select id from vends) and not ent.revenda) or ent.id is null
    group by m.m_ini
  ),
  fat_a as (
    select
      m.m_ini as periodo_inicio,
      coalesce(sum(l.valor), 0) as total
    from meses m
    left join public.lancamentos_venda_pj(p_admin_id) l
      on l.data between m.m_ini and m.m_fim
    group by m.m_ini
  )
  select
    m.m_ini,
    m.m_fim,
    to_char(m.m_ini, 'MM/YY'),
    coalesce(fe.total, 0) + coalesce(fa.total, 0)
  from meses m
  left join fat_e fe on fe.periodo_inicio = m.m_ini
  left join fat_a fa on fa.periodo_inicio = m.m_ini
  order by m.m_ini asc;
end;
$function$;

revoke all on function public.get_faturamento_12_periodos_por_admin(uuid) from public, anon;
grant execute on function public.get_faturamento_12_periodos_por_admin(uuid) to authenticated, service_role;

-- 4. Top revendedores ----------------------------------------------------------------------------

create or replace function public.get_top_revendedores_por_periodo(p_admin_id uuid)
returns table(vendedor_id uuid, nome text, faturamento numeric, total_compras bigint, periodo_inicio date, periodo_fim date)
language sql
stable
security definer
set search_path = public
as $function$
  WITH periodos AS (
    SELECT pa.vendedor_id, pa.nome, pa.periodo_inicio AS p_ini, pa.periodo_fim AS p_fim
    FROM public.v_periodos_ativos pa
    JOIN public.vendedores v ON v.id = pa.vendedor_id
    WHERE pa.administrador_id = p_admin_id
      AND v.modelo_venda = 'revendedor'
      AND (public.is_super_admin() OR p_admin_id = public.get_user_admin_id())
  ),
  compras AS (
    SELECT l.vendedor_id,
           SUM(CASE WHEN l.data BETWEEN p.p_ini AND p.p_fim THEN l.valor ELSE 0 END) AS total,
           COUNT(DISTINCT CASE WHEN l.criada_em BETWEEN p.p_ini AND p.p_fim THEN l.venda_id END) AS qtd
    FROM public.lancamentos_venda_pj(p_admin_id) l
    JOIN periodos p ON p.vendedor_id = l.vendedor_id
    GROUP BY l.vendedor_id
  )
  SELECT
    p.vendedor_id,
    p.nome,
    COALESCE(c.total, 0),
    COALESCE(c.qtd,   0),
    p.p_ini,
    p.p_fim
  FROM periodos p
  LEFT JOIN compras c ON c.vendedor_id = p.vendedor_id
  ORDER BY 3 DESC
  LIMIT 5;
$function$;

revoke all on function public.get_top_revendedores_por_periodo(uuid) from public, anon;
grant execute on function public.get_top_revendedores_por_periodo(uuid) to authenticated, service_role;
