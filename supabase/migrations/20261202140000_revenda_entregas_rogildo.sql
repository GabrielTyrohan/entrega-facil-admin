-- Correção de dados: as vendas antigas do Rogildo são de revenda.
--
-- O Rogildo de Azevedo Monteiro vendia como revendedor (preço próprio) antes de existir a Fase 9,
-- mas está cadastrado como consignado e todas as entregas dele ficaram com revenda = false. Com isso
-- elas entravam no faturamento, nos devedores e nos relatórios do dono. Aqui elas passam a ser de
-- revenda. Valores, pagamentos e estoque não mudam.
--
-- O modelo de venda dele (consignado -> revendedor, com CNPJ) é trocado pelo dono no desktop,
-- em Modelo de venda (definir_modelo_vendedor); esta migration não mexe no cadastro.

update public.entregas
set revenda = true
where vendedor_id = '00afc123-84a3-42b0-bb3e-afe2b03f1932'
  and revenda = false;
