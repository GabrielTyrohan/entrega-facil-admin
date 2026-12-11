-- Rastreio obrigatório de operações de negócio e fechamento de RPCs legadas.
-- Não altera dados existentes; a auditoria passa a valer nas próximas operações.

create or replace function public.fn_auditar_operacao_negocio()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_old jsonb := case when tg_op in ('UPDATE','DELETE') then to_jsonb(old) end;
  v_new jsonb := case when tg_op in ('INSERT','UPDATE') then to_jsonb(new) end;
  v_row jsonb := coalesce(v_new, v_old);
  v_admin uuid;
  v_uid uuid := auth.uid();
  v_actor uuid;
  v_nome text;
  v_email text;
  v_tipo text;
  v_id uuid;
  v_antes jsonb;
  v_depois jsonb;
begin
  begin v_id := nullif(v_row->>'id','')::uuid; exception when others then v_id := null; end;
  begin v_admin := nullif(v_row->>'administrador_id','')::uuid; exception when others then v_admin := null; end;
  if v_admin is null and tg_table_name='administradores' then v_admin := v_id; end if;
  if v_admin is null and v_row ? 'vendedor_id' then
    begin select administrador_id into v_admin from public.vendedores where id=(v_row->>'vendedor_id')::uuid; exception when others then null; end;
  end if;
  if v_admin is null and v_row ? 'entrega_id' then
    begin select v.administrador_id into v_admin from public.entregas e join public.vendedores v on v.id=e.vendedor_id where e.id=(v_row->>'entrega_id')::uuid; exception when others then null; end;
  end if;
  if v_admin is null and v_row ? 'venda_atacado_id' then
    begin select administrador_id into v_admin from public.vendas_atacado where id=(v_row->>'venda_atacado_id')::uuid; exception when others then null; end;
  end if;
  if v_admin is null and v_row ? 'pedido_id' then
    begin select administrador_id into v_admin from public.pedidos_vendedor where id=(v_row->>'pedido_id')::uuid; exception when others then null; end;
  end if;
  if v_admin is null and v_row ? 'compra_id' then
    begin select administrador_id into v_admin from public.compras where id=(v_row->>'compra_id')::uuid; exception when others then null; end;
  end if;
  if v_admin is null and v_row ? 'acerto_id' then
    begin select administrador_id into v_admin from public.acertos_diarios where id=(v_row->>'acerto_id')::uuid; exception when others then null; end;
  end if;
  if v_admin is null and v_row ? 'orcamento_id' then
    begin select administrador_id into v_admin from public.orcamentos_pj where id=(v_row->>'orcamento_id')::uuid; exception when others then null; end;
  end if;
  if v_admin is null and v_row ? 'venda_id' then
    begin select administrador_id into v_admin from public.vendas_atacado where id=(v_row->>'venda_id')::uuid; exception when others then null; end;
  end if;
  if v_admin is null and v_row ? 'entrega_avulsa_id' then
    begin select administrador_id into v_admin from public.entregas_avulsas where id=(v_row->>'entrega_avulsa_id')::uuid; exception when others then null; end;
  end if;
  if v_admin is null and v_row ? 'cesta_base_id' then
    begin select administrador_id into v_admin from public.cestas_base where id=(v_row->>'cesta_base_id')::uuid; exception when others then null; end;
  end if;
  if v_admin is null and v_row ? 'cesta_id' then
    begin select v.administrador_id into v_admin from public.produtos p join public.vendedores v on v.id=p.vendedor_id where p.id=(v_row->>'cesta_id')::uuid; exception when others then null; end;
  end if;
  if v_admin is null and v_row ? 'produto_id' then
    begin select v.administrador_id into v_admin from public.produtos p join public.vendedores v on v.id=p.vendedor_id where p.id=(v_row->>'produto_id')::uuid; exception when others then null; end;
  end if;
  if v_admin is null and v_row ? 'nota_fiscal_id' then
    begin select administrador_id into v_admin from public.notas_fiscais where id=(v_row->>'nota_fiscal_id')::uuid; exception when others then null; end;
  end if;

  if v_uid is not null then
    v_actor := v_uid;
    select nome,email into v_nome,v_email from public.administradores where id=v_uid;
    if found then v_tipo := 'admin';
    else
      select nome,email into v_nome,v_email from public.funcionarios where auth_user_id=v_uid and ativo=true limit 1;
      if found then v_tipo := 'funcionario';
      else
        select nome,email into v_nome,v_email from public.desenvolvedores where user_id=v_uid and ativo=true limit 1;
        if found then v_tipo := 'desenvolvedor'; end if;
      end if;
    end if;
  end if;

  if v_tipo is null and v_row ? 'vendedor_id' then
    begin
      select coalesce(auth_user_id,id), nome, email into v_actor,v_nome,v_email
      from public.vendedores where id=(v_row->>'vendedor_id')::uuid;
      if found then v_tipo := 'vendedor'; end if;
    exception when others then null; end;
  end if;
  if v_tipo is null and v_row ? 'entrega_id' then
    begin
      select coalesce(v.auth_user_id,v.id),v.nome,v.email into v_actor,v_nome,v_email
      from public.entregas e join public.vendedores v on v.id=e.vendedor_id
      where e.id=(v_row->>'entrega_id')::uuid;
      if found then v_tipo := 'vendedor'; end if;
    exception when others then null; end;
  end if;
  if v_tipo is null and v_admin is not null then
    v_actor := v_admin;
    select nome,email into v_nome,v_email from public.administradores where id=v_admin;
    v_tipo := 'admin';
  end if;
  if v_actor is null or v_tipo is null then
    raise exception 'Não foi possível identificar o responsável pela operação em %.%', tg_table_schema,tg_table_name using errcode='23514';
  end if;

  v_antes := v_old - 'senha' - 'senha_hash' - 'password' - 'token' - 'dados_bancarios' - 'certificado_base64';
  v_depois := v_new - 'senha' - 'senha_hash' - 'password' - 'token' - 'dados_bancarios' - 'certificado_base64';
  if tg_op='UPDATE' then
    select coalesce(jsonb_object_agg(k,v_antes->k),'{}'::jsonb),coalesce(jsonb_object_agg(k,v_depois->k),'{}'::jsonb)
      into v_antes,v_depois from jsonb_object_keys(v_depois) k
      where v_antes->k is distinct from v_depois->k and k not in ('updated_at','last_sync');
    if v_depois='{}'::jsonb then return new; end if;
  end if;

  insert into public.auditoria_acoes(administrador_id,usuario_id,usuario_tipo,usuario_nome,usuario_email,acao,entidade,entidade_id,dados_anteriores,dados_novos)
  values(v_admin,v_actor,v_tipo,coalesce(v_nome,v_tipo),coalesce(v_email,''),lower(tg_op),tg_table_name,v_id,v_antes,v_depois);
  if tg_op='DELETE' then return old; end if;
  return new;
end;
$$;

revoke all on function public.fn_auditar_operacao_negocio() from public, anon, authenticated;

do $$
declare t text;
begin
  foreach t in array array[
    'administradores','funcionarios','vendedores','clientes','produtos','produtos_cadastrado',
    'entregas','pagamentos','compras','compras_itens','movimentacoes_estoque','acertos_diarios',
    'acertos_lancamentos_adicionais','vendas_atacado','vendas_atacado_itens','vendas_atacado_pagamentos',
    'orcamentos_pj','orcamentos_pj_itens','lancamentos_caixa','pedidos_vendedor','pedidos_vendedor_itens',
    'entregas_avulsas','entregas_avulsas_itens','itens_entrega','notas_fiscais','notas_fiscais_itens',
    'estoque_vendedor','estoque_vendedor_itens','cestas_base','cestas_base_itens','produtos_na_cesta',
    'precos_revendedor','historico_precos'
  ] loop
    if to_regclass('public.'||t) is not null then
      execute format('drop trigger if exists trg_auditoria_operacao on public.%I',t);
      execute format('create trigger trg_auditoria_operacao after insert or update or delete on public.%I for each row execute function public.fn_auditar_operacao_negocio()',t);
    end if;
  end loop;
end $$;

-- A função antiga não verifica identidade/empresa e debita estoque por ID informado.
revoke all on function public.decrementar_estoque_vendedor_apos_sync(uuid) from public, anon, authenticated;
grant execute on function public.decrementar_estoque_vendedor_apos_sync(uuid) to service_role;

-- Funções auxiliares legadas não usadas pelos clientes atuais; chamadas agora só pelo servidor.
revoke all on function public.get_cestas_base_vendedor(uuid) from public, anon, authenticated;
grant execute on function public.get_cestas_base_vendedor(uuid) to service_role;
revoke all on function public.get_status_pagamento_vendedor_pix(uuid,text) from public, anon, authenticated;
grant execute on function public.get_status_pagamento_vendedor_pix(uuid,text) to service_role;
revoke all on function public.is_admin_email(text) from public, anon, authenticated;
grant execute on function public.is_admin_email(text) to service_role;

-- Trigger functions não devem ser invocadas via Data API.
revoke all on function public.fn_auditoria_dev() from public, anon, authenticated;
revoke all on function public.preencher_criado_por() from public, anon, authenticated;
revoke all on function public.check_saldo_vendedor() from public, anon, authenticated;
revoke all on function public.atualizar_estoque_produto() from public, anon, authenticated;
revoke all on function public.copy_nome_empresa_from_admin() from public, anon, authenticated;
revoke all on function public.registrar_saida_entrega() from public, anon, authenticated;
revoke all on function public.registrar_saida_venda_atacado() from public, anon, authenticated;
revoke all on function public.set_cliente_administrador_id() from public, anon, authenticated;
revoke all on function public.sync_nome_empresa_to_vendedores() from public, anon, authenticated;
