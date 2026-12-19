// Edge Function "enlace-acceso" v1 (19 dic 2026).
// Genera un enlace de recuperación (un solo uso, caduca) para que el local/repartidor ELIJA su contraseña en
// https://admin.rapidou.es/restablecer.html. No cambia la contraseña ni envía correos. Anota el hecho en admin_actividad.
// Permisos: administrador (cualquier cuenta) o coordinador con permiso crear_cuentas (solo establecimientos).
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, 'Content-Type': 'application/json' } });

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  try {
    const url = Deno.env.get('SUPABASE_URL')!;
    const root = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!);
    const auth = req.headers.get('Authorization') ?? '';
    const yo = createClient(url, Deno.env.get('SUPABASE_ANON_KEY')!, {
      global: { headers: { Authorization: auth } },
    });
    const { data: admin } = await yo.rpc('es_admin');
    if (admin !== true) return json({ error: 'Solo para administradores' }, 403);
    const { data: mp } = await yo.rpc('admin_mis_permisos');
    const pleno = mp?.principal === true || mp?.rol === 'administrador';
    if (!pleno && !(mp?.rol === 'coordinador' && mp?.crear_cuentas === true)) {
      return json({ error: 'No tienes permiso para generar enlaces de acceso' }, 403);
    }
    const { data: u } = await root.auth.getUser(auth.replace(/^Bearer\s+/i, ''));
    const quien = u?.user?.id ?? null;

    const b = await req.json();
    const id = String(b.id ?? '').trim();
    if (!/^[0-9a-f-]{36}$/i.test(id)) return json({ error: 'Cuenta no válida' }, 400);

    const { data: p } = await root.from('perfiles').select('email,tipo,estado_cuenta').eq('id', id).maybeSingle();
    if (!p?.email) return json({ error: 'No se encontró la cuenta' }, 404);
    if (!pleno && p.tipo === 'repartidor') return json({ error: 'El coordinador solo gestiona establecimientos' }, 403);

    const { data: l, error } = await root.auth.admin.generateLink({
      type: 'recovery',
      email: p.email,
      options: { redirectTo: 'https://admin.rapidou.es/restablecer.html' },
    });
    if (error) return json({ error: 'No se pudo generar el enlace: ' + error.message });

    await root.from('admin_actividad').insert({ admin_id: quien, accion: 'Generó un enlace de acceso (elegir contraseña)', objetivo: id });
    return json({ ok: true, email: p.email, enlace: l?.properties?.action_link });
  } catch (e) {
    return json({ error: String((e as Error)?.message ?? e) });
  }
});
