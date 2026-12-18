-- RapidOU · actualización 1.76 · Gestión de cuentas, etapa 1 (solo lectura)
-- Función NUEVA; no modifica tablas ni funciones existentes (admin_cuentas 1_39c queda como está).
-- Permiso: cualquier administrador activo (grupo 'consulta' = solo ver).
-- Solo devuelve cuentas con ficha (restaurantes y repartidores); los administradores van en su pantalla.
-- No devuelve contraseñas, hashes ni tokens; del esquema auth solo fecha de alta, último acceso y correo confirmado.
-- Estado de gestión (derivado, sin columnas nuevas):
--   baja        = eliminado_en no nulo
--   pendiente   = estado_cuenta 'pendiente'
--   suspendida  = aprobada y activo = false
--   en_revision = aprobada y activa, con foto de perfil pendiente o documento subido sin verificar
--                 (los documentos NO son obligatorios: solo cuentan si el repartidor los ha subido)
--   activa      = el resto de aprobadas
-- El estado operativo (en línea, pedido en curso) va aparte en 'en_linea'.
create or replace function public.admin_gestion_cuentas()
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
begin
  if not es_admin_grupo('consulta') then raise exception 'Solo para administradores'; end if;
  return coalesce((
    select jsonb_agg(t order by t.orden, t.creado_en desc)
    from (
      select
        p.id, p.tipo::text as tipo, p.nombre, p.apellido, rs.nombre_local as local,
        coalesce(p.email, u.email) as email, p.telefono,
        case
          when p.eliminado_en is not null then 'baja'
          when p.estado_cuenta = 'pendiente' then 'pendiente'
          when p.estado_cuenta = 'rechazada' then 'baja'
          when not p.activo then 'suspendida'
          when rp.foto_estado = 'pendiente' or (p.doc_subido_en is not null and p.doc_verificado_en is null) then 'en_revision'
          else 'activa'
        end as estado,
        case
          when rp.foto_estado = 'pendiente' then 'foto'
          when p.doc_subido_en is not null and p.doc_verificado_en is null then 'documento'
        end as motivo_revision,
        p.estado_cuenta, p.activo, p.eliminado_en is not null as eliminada,
        u.created_at as creado_en, u.last_sign_in_at as ultimo_acceso,
        coalesce(rp.disponible and p.activo, false) as en_linea,
        p.acepta_condiciones_en is not null as condiciones,
        case when p.eliminado_en is not null then 5 when p.estado_cuenta = 'pendiente' then 1
             when not p.activo then 4 else 3 end as orden
      from perfiles p
      join auth.users u on u.id = p.id
      left join restaurantes rs on rs.perfil_id = p.id
      left join repartidores rp on rp.perfil_id = p.id
    ) t), '[]'::jsonb);
end;
$$;
revoke all on function public.admin_gestion_cuentas() from public, anon;
grant execute on function public.admin_gestion_cuentas() to authenticated;
