import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.58.0'

// Publicar com verify_jwt = false: o app consulta com a chave anônima, sem sessão
// (o bloqueio derruba a sessão do celular). Só responde se o celular está bloqueado.

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
}

const supabaseAdmin = createClient(
  Deno.env.get('SUPABASE_URL')!,
  Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
)

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

function resposta(status: number, corpo: Record<string, unknown>) {
  return new Response(JSON.stringify(corpo), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
  })
}

async function sha256(value: string): Promise<string> {
  const data = new TextEncoder().encode(value)
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', data))
  return Array.from(digest).map(b => b.toString(16).padStart(2, '0')).join('')
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders })

  try {
    if (req.method !== 'POST') return resposta(405, { success: false, message: 'Método não permitido' })

    const body = await req.json().catch(() => ({}))
    const vendedorId = String(body?.vendedorId || '').trim()
    const deviceId = String(body?.deviceId || '').trim()

    if (!UUID.test(vendedorId) || !deviceId || deviceId.length > 200) {
      return resposta(400, { success: false, message: 'Dados inválidos' })
    }

    const { data, error } = await supabaseAdmin.rpc('verificar_aparelho_vendedor', {
      p_vendedor_id: vendedorId,
      p_device_hash: await sha256(deviceId),
    })

    if (error) throw new Error('Erro ao verificar o celular')

    return resposta(200, { success: true, bloqueado: data === true })
  } catch (error) {
    console.error('[verificar-aparelho-vendedor]', error instanceof Error ? error.message : error)
    return resposta(500, { success: false, message: 'Falha ao verificar o celular' })
  }
})
