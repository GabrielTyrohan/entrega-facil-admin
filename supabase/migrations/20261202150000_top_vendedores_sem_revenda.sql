-- Top vendedores do painel do dono: ignora as entregas de revenda.
--
-- O ranking somava todas as entregas do vendedor no período, inclusive as que o revendedor (Fase 9)
-- faz aos clientes dele com o preço dele. Essas vendas não são do dono e o resto do painel já as tira
-- (faturamento, devedores, relatórios). O revendedor passa a entrar só com as compras que fez do dono
-- (vendas_atacado); o consignado continua igual.

create or replace function public.get_top_vendedores_por_periodo(p_admin_id uuid)
returns table(vendedor_id uuid, nome text, faturamento numeric, total_entregas bigint, periodo_inicio date, periodo_fim date)
language sql
stable
security definer
set search_path = public
as $function$
  WITH periodos AS (
    SELECT vendedor_id, nome, periodo_inicio AS p_ini, periodo_fim AS p_fim
    FROM public.v_periodos_ativos
    WHERE administrador_id = p_admin_id
      AND (public.is_super_admin() OR p_admin_id = public.get_user_admin_id())
  ),
  fat_e AS (
    SELECT e.vendedor_id, SUM(e.valor) AS total, COUNT(*) AS qtd
    FROM public.entregas e
    JOIN periodos p ON p.vendedor_id = e.vendedor_id
    WHERE e.data_entrega BETWEEN p.p_ini AND p.p_fim
      AND NOT coalesce(e.revenda, false)
    GROUP BY e.vendedor_id
  ),
  fat_a AS (
    SELECT va.vendedor_id, SUM(va.valor_total) AS total, COUNT(*) AS qtd
    FROM public.vendas_atacado va
    JOIN periodos p ON p.vendedor_id = va.vendedor_id
    WHERE va.administrador_id = p_admin_id
      AND va.created_at::date BETWEEN p.p_ini AND p.p_fim
    GROUP BY va.vendedor_id
  )
  SELECT
    p.vendedor_id,
    p.nome,
    COALESCE(fe.total, 0) + COALESCE(fa.total, 0),
    COALESCE(fe.qtd,   0) + COALESCE(fa.qtd,   0),
    p.p_ini,
    p.p_fim
  FROM periodos p
  LEFT JOIN fat_e fe ON fe.vendedor_id = p.vendedor_id
  LEFT JOIN fat_a fa ON fa.vendedor_id = p.vendedor_id
  ORDER BY 3 DESC
  LIMIT 5;
$function$;

revoke all on function public.get_top_vendedores_por_periodo(uuid) from public, anon;
grant execute on function public.get_top_vendedores_por_periodo(uuid) to authenticated, service_role;
