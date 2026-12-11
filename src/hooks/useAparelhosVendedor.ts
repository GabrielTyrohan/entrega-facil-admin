import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { supabase } from '@/lib/supabase';
import { useAuth } from '@/contexts/AuthContext';

export type StatusAparelho = 'pendente' | 'liberado' | 'bloqueado';

export interface AparelhoVendedor {
  id: string;
  vendedor_id: string;
  vendedor_nome: string;
  status: StatusAparelho;
  app_version: string | null;
  criado_em: string;
  ultimo_acesso_em: string;
}

export const APARELHOS_QUERY_KEY = 'aparelhos-vendedor';

/** Celulares de um vendedor, ou de todos quando não há vendedorId. */
export function useAparelhosVendedor(vendedorId?: string) {
  const { adminId } = useAuth();
  return useQuery({
    queryKey: [APARELHOS_QUERY_KEY, adminId, vendedorId ?? 'todos'],
    enabled: !!adminId,
    // O vendedor fica esperando na rua: o pedido de liberação precisa aparecer logo.
    refetchInterval: 30_000,
    queryFn: async (): Promise<AparelhoVendedor[]> => {
      const { data, error } = await supabase.rpc('listar_aparelhos_vendedor', {
        p_vendedor_id: vendedorId ?? null,
      });
      if (error) throw error;
      return (data ?? []) as AparelhoVendedor[];
    },
  });
}

export function useDecidirAparelho() {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: async ({ aparelhoId, liberar }: { aparelhoId: string; liberar: boolean }) => {
      const { error } = await supabase.rpc('decidir_aparelho_vendedor', {
        p_aparelho_id: aparelhoId,
        p_liberar: liberar,
      });
      if (error) throw error;
    },
    onSuccess: () => queryClient.invalidateQueries({ queryKey: [APARELHOS_QUERY_KEY] }),
  });
}
