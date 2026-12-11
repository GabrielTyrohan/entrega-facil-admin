import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent, waitFor } from '@testing-library/react';
import React from 'react';

const { mockDecidir, mockToastError, mockToastSuccess, estado } = vi.hoisted(() => ({
  mockDecidir: vi.fn(),
  mockToastError: vi.fn(),
  mockToastSuccess: vi.fn(),
  estado: { dados: [] as unknown[], isError: false },
}));

vi.mock('@/hooks/useAparelhosVendedor', () => ({
  useAparelhosVendedor: () => ({ data: estado.dados, isLoading: false, isError: estado.isError }),
  useDecidirAparelho: () => ({ mutateAsync: mockDecidir, isPending: false }),
}));

vi.mock('@/utils/toast', () => ({
  toast: { success: mockToastSuccess, error: mockToastError },
}));

import AparelhosVendedorCard from '@/components/vendedores/AparelhosVendedorCard';

const aparelho = (extra: Record<string, unknown> = {}) => ({
  id: 'ap-1',
  vendedor_id: 'v-1',
  vendedor_nome: 'Joao',
  status: 'pendente',
  app_version: '1.0.16',
  criado_em: '2026-12-11T12:00:00Z',
  ultimo_acesso_em: '2026-12-11T12:00:00Z',
  ...extra,
});

describe('AparelhosVendedorCard', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    estado.dados = [];
    estado.isError = false;
    mockDecidir.mockResolvedValue(undefined);
  });

  it('na lista de vendedores some quando ninguém espera liberação', () => {
    estado.dados = [aparelho({ status: 'liberado' })];
    const { container } = render(<AparelhosVendedorCard />);
    expect(container.firstChild).toBeNull();
  });

  it('na lista de vendedores mostra só quem espera e libera com um clique', async () => {
    estado.dados = [aparelho(), aparelho({ id: 'ap-2', vendedor_nome: 'Maria', status: 'liberado' })];
    render(<AparelhosVendedorCard />);

    expect(screen.getByText('Joao')).toBeTruthy();
    expect(screen.queryByText('Maria')).toBeNull();

    fireEvent.click(screen.getByRole('button', { name: 'Liberar' }));
    await waitFor(() => expect(mockDecidir).toHaveBeenCalledWith({ aparelhoId: 'ap-1', liberar: true }));
    expect(mockToastSuccess).toHaveBeenCalled();
  });

  it('na tela do vendedor mostra todos e só bloqueia depois de confirmar', async () => {
    estado.dados = [aparelho({ status: 'liberado' })];
    const confirmar = vi.spyOn(window, 'confirm');

    render(<AparelhosVendedorCard vendedorId="v-1" />);
    expect(screen.getByText('Liberado')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Liberar' })).toBeNull();

    confirmar.mockReturnValueOnce(false);
    fireEvent.click(screen.getByRole('button', { name: 'Bloquear' }));
    expect(mockDecidir).not.toHaveBeenCalled();

    confirmar.mockReturnValueOnce(true);
    fireEvent.click(screen.getByRole('button', { name: 'Bloquear' }));
    await waitFor(() => expect(mockDecidir).toHaveBeenCalledWith({ aparelhoId: 'ap-1', liberar: false }));
    confirmar.mockRestore();
  });

  it('avisa em português quando o servidor recusa', async () => {
    estado.dados = [aparelho()];
    mockDecidir.mockRejectedValueOnce({ message: 'Sem permissão para liberar ou bloquear celulares' });
    render(<AparelhosVendedorCard />);

    fireEvent.click(screen.getByRole('button', { name: 'Liberar' }));
    await waitFor(() => expect(mockToastError).toHaveBeenCalled());
    expect(String(mockToastError.mock.calls[0][0])).toContain('Sem permissão');
  });

  it('mostra erro de carga na tela do vendedor', () => {
    estado.isError = true;
    render(<AparelhosVendedorCard vendedorId="v-1" />);
    expect(screen.getByText('Não foi possível carregar os celulares.')).toBeTruthy();
  });
});
