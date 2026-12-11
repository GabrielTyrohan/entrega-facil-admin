import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.58.0'

// Publicar com verify_jwt = false: o vendedor ainda não tem sessão quando faz login.
// Toda a regra (senha, limite de tentativas e aparelho liberado) está em login_vendedor_aparelho.

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
}

const supabaseAdmin = createClient(
  Deno.env.get('SUPABASE_URL')!,
  Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
)

function resposta(status: number, corpo: Record<string, unknown>) {
  return new Response(JSON.stringify(corpo), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
  })
}

// O app lê `message`; `error` fica para versões antigas.
function recusa(status: number, mensagem: string) {
  return resposta(status, { success: false, message: mensagem, error: mensagem })
}

function b64url(bytes: Uint8Array): string {
  let s = ''
  for (const b of bytes) s += String.fromCharCode(b)
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '')
}

async function sha256(value: string): Promise<string> {
  const data = new TextEncoder().encode(value)
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', data))
  return Array.from(digest).map(b => b.toString(16).padStart(2, '0')).join('')
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders })

  try {
    if (req.method !== 'POST') return recusa(405, 'Método não permitido')

    const body = await req.json().catch(() => ({}))
    const nome = String(body?.nome || '').trim()
    const senha = String(body?.senha || '').trim()
    const deviceId = body?.deviceId ? String(body.deviceId) : ''
    const appVersion = body?.appVersion ? String(body.appVersion).slice(0, 50) : null
    const appBuild = body?.appBuild ? String(body.appBuild).slice(0, 50) : null

    if (!nome || !senha) return recusa(400, 'Nome e senha são obrigatórios')

    const deviceHash = deviceId ? await sha256(deviceId) : null

    const { data, error } = await supabaseAdmin.rpc('login_vendedor_aparelho', {
      p_nome: nome,
      p_senha: senha,
      p_device_hash: deviceHash,
      p_app_version: appVersion,
    })

    if (error) throw new Error('Erro ao validar credenciais')
    if (!data?.success || !data?.vendedor?.id) {
      return recusa(Number(data?.http) || 401, data?.message || 'Usuário ou senha inválidos')
    }

    const vendedor = data.vendedor

    const tokenBytes = crypto.getRandomValues(new Uint8Array(32))
    const token = b64url(tokenBytes)
    const tokenHash = await sha256(token)
    const expira = new Date(Date.now() + 30 * 24 * 60 * 60 * 1000)

    const { error: insertError } = await supabaseAdmin
      .from('vendedor_sessoes')
      .insert({
        vendedor_id: vendedor.id,
        token_hash: tokenHash,
        device_id_hash: deviceHash,
        app_version: appVersion,
        app_build: appBuild,
        expira_em: expira.toISOString(),
      })

    if (insertError) throw new Error('Não foi possível criar a sessão segura')

    const safeVendedor = {
      id: vendedor.id,
      administrador_id: vendedor.administrador_id,
      nome: vendedor.nome,
      sobrenome: vendedor.sobrenome ?? null,
      email: vendedor.email ?? null,
      telefone: vendedor.telefone ?? null,
      percentual_minimo: vendedor.percentual_minimo ?? 0,
      endereco: vendedor.endereco ?? null,
      data_inicio: vendedor.data_inicio ?? null,
      tipo_vinculo: vendedor.tipo_vinculo ?? null,
      contrato: vendedor.contrato ?? null,
      contrato_arquivo_url: vendedor.contrato_arquivo_url ?? null,
      status: vendedor.status ?? null,
      tipo_cobranca: vendedor.tipo_cobranca ?? null,
      valor_assinatura: vendedor.valor_assinatura ?? null,
      status_pagamento_vendedor: vendedor.status_pagamento_vendedor ?? null,
      data_vencimento_vendedor: vendedor.data_vencimento_vendedor ?? null,
      assinatura_ativa: vendedor.assinatura_ativa ?? false,
      nome_empresa: vendedor.nome_empresa ?? null,
      dia_fechamento: vendedor.dia_fechamento ?? 1,
      bloqueado: vendedor.bloqueado ?? false,
    }

    return resposta(200, { success: true, token, expiresAt: expira.toISOString(), vendedor: safeVendedor })
  } catch (error) {
    console.error('[login-vendedor-seguro]', error instanceof Error ? error.message : error)
    return recusa(500, 'Falha ao autenticar vendedor')
  }
})
