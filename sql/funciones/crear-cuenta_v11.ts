// Edge Function "crear-cuenta" v11 (18 dic 2026, panel del coordinador). NO DESPLEGADA: requiere OK de Brais y SQL 1_89 aplicado.
// Administrador: igual que v10 (restaurante o repartidor, con contraseña).
// Coordinador CON permiso crear_cuentas: solo restaurante, tarifa estándar, sin contraseña: se devuelve un enlace de acceso (recuperación).
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, 'Content-Type': 'application/json' } });
const t = (v: unknown) => String(v ?? '').trim();

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  let creado: string | null = null;
  const url = Deno.env.get('SUPABASE_URL')!;
  const root = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!);
  try {
    const yo = createClient(url, Deno.env.get('SUPABASE_ANON_KEY')!, {
      global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } },
    });
    const { data: admin } = await yo.rpc('es_admin');
    if (admin !== true) return json({ error: 'Solo para administradores' }, 403);
    // v11: ¿administrador pleno o coordinador con permiso?
    const { data: mp } = await yo.rpc('admin_mis_permisos');
    const pleno = mp?.principal === true || mp?.rol === 'administrador';
    if (!pleno && !(mp?.rol === 'coordinador' && mp?.crear_cuentas === true)) {
      return json({ error: 'No tienes permiso para crear cuentas' }, 403);
    }

    const b = await req.json();
    const tipo = t(b.tipo);
    const email = t(b.email).toLowerCase();
    const sinClave = !pleno; // el coordinador nunca elige contraseña
    // contraseña aleatoria que nadie ve; la persona elegirá la suya con el enlace
    const password = sinClave ? crypto.randomUUID() + crypto.randomUUID() : String(b.password ?? '');
    const nombre = t(b.nombre);
    const telefono = t(b.telefono).replace(/\D/g, '');

    if (tipo !== 'restaurante' && tipo !== 'repartidor') return json({ error: 'Tipo de cuenta no válido' });
    if (!pleno && tipo !== 'restaurante') return json({ error: 'El coordinador solo crea establecimientos' }, 403);
    if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) return json({ error: 'El correo no es válido' });
    if (password.length < 6) return json({ error: 'La contraseña debe tener al menos 6 caracteres' });
    if (nombre.length < 2) return json({ error: 'El nombre es obligatorio' });
    if (tipo === 'restaurante' && t(b.local).length < 2) return json({ error: 'Escribe el nombre del restaurante' });
    if (tipo === 'repartidor' && t(b.matricula).length < 3) return json({ error: 'Escribe la matrícula de la moto' });

    const { data: igualCorreo } = await root.from('perfiles').select('id').eq('email', email).maybeSingle();
    if (igualCorreo) return json({ error: 'Ya existe una cuenta con ese correo' });
    if (telefono) {
      const { data: igualTel } = await root.from('perfiles').select('id').eq('telefono', telefono).maybeSingle();
      if (igualTel) return json({ error: 'Ya existe una cuenta con ese teléfono' });
    }

    const { data: u, error: eU } = await root.auth.admin.createUser({
      email,
      password,
      email_confirm: true,
      user_metadata: {
        tipo, nombre, apellido: t(b.apellido), telefono,
        direccion: t(b.direccion), matricula: t(b.matricula),
      },
    });
    if (eU || !u?.user) {
      const m = String(eU?.message ?? '');
      return json({ error: /already|registered/i.test(m) ? 'Ya existe una cuenta con ese correo' : 'No se pudo crear la cuenta: ' + m });
    }
    creado = u.user.id;

    let r;
    if (!pleno) {
      // v11: coordinador. Todo en una función de BD que no toca la tarifa y deja registro.
      r = await yo.rpc('admin_cuenta_inicial', {
        p_id: creado, p_nombre: nombre, p_apellido: t(b.apellido), p_telefono: telefono,
        p_local: t(b.local), p_cif: t(b.cif), p_telefono_local: t(b.telefono_local), p_direccion: t(b.direccion),
        p_lat: b.lat == null || b.lat === '' ? null : Number(b.lat),
        p_lng: b.lng == null || b.lng === '' ? null : Number(b.lng),
      });
    } else {
      r = await yo.rpc('admin_resolver_cuenta', { p_id: creado, p_aprobar: true });
      if (r.error) throw new Error(r.error.message);
      if (tipo === 'restaurante') {
        const tarifa = b.tarifa_cent == null || b.tarifa_cent === '' ? null : Math.round(Number(b.tarifa_cent));
        r = await yo.rpc('admin_editar_restaurante', {
          p_id: creado, p_nombre: nombre, p_apellido: t(b.apellido), p_telefono: telefono,
          p_local: t(b.local), p_cif: t(b.cif), p_telefono_local: t(b.telefono_local), p_direccion: t(b.direccion),
          p_tarifa_cent: tarifa != null && tarifa >= 0 ? tarifa : null,
          p_lat: b.lat == null || b.lat === '' ? null : Number(b.lat),
          p_lng: b.lng == null || b.lng === '' ? null : Number(b.lng),
        });
      } else {
        r = await yo.rpc('admin_editar_repartidor', {
          p_id: creado, p_nombre: nombre, p_apellido: t(b.apellido), p_telefono: telefono,
          p_dni: t(b.dni), p_moto: t(b.moto), p_matricula: t(b.matricula).toUpperCase(),
        });
      }
    }
    if (r.error) throw new Error(r.error.message);

    // v11: enlace de acceso para el coordinador (caduca; la persona elige su contraseña)
    let enlace: string | undefined;
    if (sinClave) {
      const { data: l, error: eL } = await root.auth.admin.generateLink({ type: 'recovery', email });
      if (eL) throw new Error('Cuenta lista, pero no se pudo generar el enlace: ' + eL.message);
      enlace = l?.properties?.action_link;
    }
    return json({ ok: true, id: creado, email, enlace });
  } catch (e) {
    if (creado) await root.auth.admin.deleteUser(creado).catch(() => {});
    const m = String((e as Error)?.message ?? e);
    return json({ error: /duplicate|unique/i.test(m) ? 'Ya existe una cuenta con ese CIF, DNI o dato repetido' : m });
  }
});
