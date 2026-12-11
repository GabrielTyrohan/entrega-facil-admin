-- O app do vendedor pergunta, ao abrir, se este celular foi bloqueado pelo escritório.
-- Usada só pela Edge Function verificar-aparelho-vendedor. O código do celular é um
-- UUID aleatório e secreto, então só o próprio aparelho consegue consultar o seu status.

create or replace function public.verificar_aparelho_vendedor(p_vendedor_id uuid, p_device_hash text)
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if auth.role() is distinct from 'service_role' then
    raise exception 'Sem permissão' using errcode = '42501';
  end if;

  return exists (
    select 1
    from public.vendedor_aparelhos a
    where a.vendedor_id = p_vendedor_id
      and a.device_hash = nullif(trim(p_device_hash), '')
      and a.status = 'bloqueado'
  );
end;
$$;
revoke all on function public.verificar_aparelho_vendedor(uuid, text) from public, anon, authenticated;
grant execute on function public.verificar_aparelho_vendedor(uuid, text) to service_role;
