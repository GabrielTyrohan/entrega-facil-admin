import React from 'react';
import { Smartphone } from 'lucide-react';
import { toast } from '@/utils/toast';
import { useAparelhosVendedor, useDecidirAparelho, type AparelhoVendedor, type StatusAparelho } from '@/hooks/useAparelhosVendedor';

interface Props {
  /** Com o id: todos os celulares do vendedor. Sem o id: só os que esperam liberação (some se não houver). */
  vendedorId?: string;
}

const ROTULO: Record<StatusAparelho, { texto: string; cor: string }> = {
  pendente: { texto: 'Esperando liberação', cor: 'bg-amber-100 text-amber-800 dark:bg-amber-500/20 dark:text-amber-300' },
  liberado: { texto: 'Liberado', cor: 'bg-green-100 text-green-800 dark:bg-green-500/20 dark:text-green-300' },
  bloqueado: { texto: 'Bloqueado', cor: 'bg-red-100 text-red-800 dark:bg-red-500/20 dark:text-red-300' },
};

const quando = (iso: string) =>
  new Date(iso).toLocaleString('pt-BR', { day: '2-digit', month: '2-digit', year: 'numeric', hour: '2-digit', minute: '2-digit' });

const AparelhosVendedorCard: React.FC<Props> = ({ vendedorId }) => {
  const { data = [], isLoading, isError } = useAparelhosVendedor(vendedorId);
  const decidir = useDecidirAparelho();
  const aparelhos = vendedorId ? data : data.filter((a) => a.status === 'pendente');

  if (!vendedorId && aparelhos.length === 0) return null;

  const mudar = async (a: AparelhoVendedor, liberar: boolean) => {
    if (!liberar && !window.confirm(`Bloquear este celular de ${a.vendedor_nome}? Ele será desconectado do app.`)) return;
    try {
      await decidir.mutateAsync({ aparelhoId: a.id, liberar });
      toast.success(liberar ? 'Celular liberado. Peça para o vendedor entrar de novo.' : 'Celular bloqueado');
    } catch (e) {
      const mensagem = e && typeof e === 'object' && 'message' in e ? String((e as { message: string }).message) : 'tente de novo';
      toast.error('Não foi possível salvar: ' + mensagem);
    }
  };

  return (
    <div className="bg-white dark:bg-gray-800 rounded-lg p-6 shadow-sm border border-gray-200 dark:border-gray-700">
      <div className="flex items-center space-x-3 mb-1">
        <Smartphone className="w-5 h-5 text-gray-600 dark:text-gray-400" />
        <h2 className="text-lg font-semibold text-gray-900 dark:text-white">
          {vendedorId ? 'Celulares do vendedor' : 'Celulares esperando liberação'}
        </h2>
      </div>
      <p className="mb-4 text-[13px] text-gray-600 dark:text-gray-400">
        {vendedorId
          ? 'O app só entra em celular liberado. Se o aparelho for perdido ou roubado, bloqueie.'
          : 'Libere só se o vendedor confirmar que está tentando entrar em um celular novo.'}
      </p>

      {isLoading ? (
        <p className="text-sm text-gray-500 dark:text-gray-400">Carregando…</p>
      ) : isError ? (
        <p className="text-sm text-red-600 dark:text-red-400">Não foi possível carregar os celulares.</p>
      ) : aparelhos.length === 0 ? (
        <p className="text-sm text-gray-500 dark:text-gray-400">
          Nenhum celular ainda. Ele aparece aqui quando o vendedor entrar no app.
        </p>
      ) : (
        <ul className="divide-y divide-gray-200 dark:divide-gray-700">
          {aparelhos.map((a) => (
            <li key={a.id} className="flex flex-wrap items-center justify-between gap-3 py-3">
              <div>
                <div className="flex items-center gap-2">
                  {!vendedorId && <span className="text-sm font-semibold text-gray-900 dark:text-white">{a.vendedor_nome}</span>}
                  <span className={`rounded-full px-2 py-0.5 text-xs font-medium ${ROTULO[a.status].cor}`}>{ROTULO[a.status].texto}</span>
                </div>
                <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">
                  Primeira tentativa: {quando(a.criado_em)} · Último acesso: {quando(a.ultimo_acesso_em)}
                  {a.app_version && ` · App ${a.app_version}`}
                </p>
              </div>
              <div className="flex gap-2">
                {a.status !== 'liberado' && (
                  <button
                    type="button"
                    onClick={() => mudar(a, true)}
                    disabled={decidir.isPending}
                    className="rounded-lg bg-blue-600 px-3 py-1.5 text-sm font-medium text-white hover:bg-blue-700 disabled:opacity-50"
                  >
                    Liberar
                  </button>
                )}
                {a.status !== 'bloqueado' && (
                  <button
                    type="button"
                    onClick={() => mudar(a, false)}
                    disabled={decidir.isPending}
                    className="rounded-lg border border-red-300 px-3 py-1.5 text-sm font-medium text-red-700 hover:bg-red-50 disabled:opacity-50 dark:border-red-500/50 dark:text-red-300 dark:hover:bg-red-500/10"
                  >
                    Bloquear
                  </button>
                )}
              </div>
            </li>
          ))}
        </ul>
      )}
    </div>
  );
};

export default AparelhosVendedorCard;
