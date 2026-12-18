-- Vuelta atrás de 1_89: restaura cancelar sin motivo, baja directa y permisos sin crear_cuentas.
-- (la columna crear_cuentas se deja: es inofensiva; para quitarla: alter table admin_permisos drop column crear_cuentas;)
create or replace function public.admin_cancelar_pedido(p_id bigint) returns void
 language plpgsql security definer set search_path to 'public' as $$
declare rep uuid; est estado_pedido;
begin
  if not es_admin_grupo('operacion') then raise exception 'Solo para administradores'; end if;
  select repartidor_id, estado into rep, est from pedidos where id = p_id for update;
  if not found then raise exception 'El pedido no existe'; end if;
  if est not in ('solicitado', 'asignado', 'aceptado', 'recogido') then raise exception 'Este pedido ya está entregado o cancelado'; end if;
  if rep is not null then
    insert into pedido_rechazos (pedido_id, repartidor_id, motivo) values (p_id, rep, 'cancelado por administrador')
    on conflict (pedido_id, repartidor_id) do update set motivo = excluded.motivo, en = now();
  end if;
  update pedidos set estado = 'cancelado', incidencia = true where id = p_id;
  perform asignar_pendientes();
end; $$;
drop function if exists public.admin_cancelar_pedido(bigint, text);
drop function if exists public.admin_cuenta_inicial(uuid, text, text, text, text, text, text, text, double precision, double precision);

-- Restaurar permisos y baja directa (definiciones anteriores a 1_89)
create or replace function public.tiene_permiso(p_permiso text) returns boolean
 language sql stable security definer set search_path to 'public' as $$
  select case
    when p_permiso not in ('ver_documentos', 'exportar_csv', 'asignar_oferta', 'imponer', 'prioridad_fijos') then false
    when not es_admin() then false
    when es_admin_principal() then true
    else coalesce((select (to_jsonb(ap) ->> p_permiso)::boolean from admin_permisos ap where ap.admin_id = auth.uid()), false)
  end;
$$;

create or replace function public.admin_set_permiso(p_admin uuid, p_permiso text, p_valor boolean) returns void
 language plpgsql security definer set search_path to 'public' as $$
begin
  if not es_admin_principal() then raise exception 'Solo el administrador principal'; end if;
  if p_permiso not in ('ver_documentos', 'exportar_csv', 'asignar_oferta', 'imponer', 'prioridad_fijos') then
    raise exception 'Permiso no válido'; end if;
  if not exists (select 1 from admins where perfil_id = p_admin) then raise exception 'Ese usuario no es administrador'; end if;
  if p_admin = (select perfil_id from admins order by creado_en, perfil_id limit 1) then
    raise exception 'El administrador principal siempre tiene todos los permisos'; end if;
  insert into admin_permisos (admin_id) values (p_admin) on conflict (admin_id) do nothing;
  execute format('update admin_permisos set %I = $1, actualizado_en = now(), actualizado_por = auth.uid() where admin_id = $2', p_permiso)
    using coalesce(p_valor, false), p_admin;
  perform log_admin('Cambió un permiso de administrador', p_admin, p_permiso || ': ' || case when coalesce(p_valor, false) then 'activado' else 'desactivado' end);
end; $$;

create or replace function public.admin_mis_permisos() returns jsonb
 language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not es_admin() then raise exception 'Solo para administradores'; end if;
  return jsonb_build_object(
    'principal', es_admin_principal(),
    'rol', case when es_admin_principal() then 'administrador' else (select rol from admins where perfil_id = auth.uid()) end,
    'ver_documentos', tiene_permiso('ver_documentos'),
    'exportar_csv', tiene_permiso('exportar_csv'),
    'asignar_oferta', tiene_permiso('asignar_oferta'),
    'imponer', tiene_permiso('imponer'),
    'prioridad_fijos', tiene_permiso('prioridad_fijos'));
end; $$;

create or replace function public.admin_permisos_lista() returns jsonb
 language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not es_admin_principal() then raise exception 'Solo el administrador principal'; end if;
  return coalesce((select jsonb_agg(x order by ord) from (
    select a.creado_en as ord, jsonb_build_object(
      'id', a.perfil_id,
      'nombre', coalesce(nullif(trim(a.nombre), ''), nullif(trim(coalesce(p.nombre, '') || ' ' || coalesce(p.apellido, '')), '')),
      'email', u.email,
      'rol', case when a.perfil_id = pr.perfil_id then 'administrador' else a.rol end,
      'activo', a.activo,
      'principal', a.perfil_id = pr.perfil_id,
      'ultimo_acceso', u.last_sign_in_at,
      'creado_en', a.creado_en,
      'ver_documentos', (a.perfil_id = pr.perfil_id) or coalesce(ap.ver_documentos, false),
      'exportar_csv', (a.perfil_id = pr.perfil_id) or coalesce(ap.exportar_csv, false),
      'asignar_oferta', (a.perfil_id = pr.perfil_id) or coalesce(ap.asignar_oferta, false),
      'imponer', (a.perfil_id = pr.perfil_id) or coalesce(ap.imponer, false),
      'prioridad_fijos', (a.perfil_id = pr.perfil_id) or coalesce(ap.prioridad_fijos, false)) as x
    from admins a
    cross join (select perfil_id from admins order by creado_en, perfil_id limit 1) pr
    left join auth.users u on u.id = a.perfil_id
    left join perfiles p on p.id = a.perfil_id
    left join admin_permisos ap on ap.admin_id = a.perfil_id) t), '[]'::jsonb);
end; $$;

create or replace function public.admin_cuenta_estado(p_id uuid, p_accion text, p_motivo text default null, p_detalle text default null) returns void
 language plpgsql security definer set search_path to 'public' as $$
declare
  adm uuid := auth.uid(); c record;
  m text := nullif(trim(coalesce(p_motivo, '')), ''); d text := nullif(trim(coalesce(p_detalle, '')), '');
  ped record; txt text;
begin
  if not es_admin_grupo('operacion') then raise exception 'No tienes permiso para esta acción'; end if;
  if p_id = adm then raise exception 'No puedes cambiar el estado de tu propia cuenta'; end if;
  if exists (select 1 from admins where perfil_id = p_id) then raise exception 'Las cuentas de administrador se gestionan en Administradores'; end if;
  select * into c from perfiles where id = p_id;
  if not found then raise exception 'Cuenta no encontrada'; end if;
  if p_accion in ('suspender', 'baja') and m is null then raise exception 'Indica el motivo'; end if;

  if p_accion = 'suspender' then
    if c.eliminado_en is not null then raise exception 'La cuenta está de baja'; end if;
    if c.estado_cuenta is distinct from 'aprobada' then raise exception 'Solo se suspenden cuentas aprobadas'; end if;
    update perfiles set activo = false, estado_motivo = m, estado_cambiado_en = now(), estado_cambiado_por = adm where id = p_id;
    txt := 'Suspendió la cuenta';
  elsif p_accion = 'reactivar' then
    if c.eliminado_en is not null then raise exception 'La cuenta está de baja: recupérala primero'; end if;
    update perfiles set activo = true, estado_motivo = null, estado_cambiado_en = now(), estado_cambiado_por = adm where id = p_id;
    txt := 'Reactivó la cuenta';
  elsif p_accion = 'baja' then
    if c.eliminado_en is not null then raise exception 'La cuenta ya está de baja'; end if;
    update perfiles set eliminado_en = now(), activo = false, estado_motivo = m, estado_cambiado_en = now(), estado_cambiado_por = adm
     where id = p_id and purgada_en is null;
    txt := 'Dio de baja la cuenta';
  elsif p_accion = 'recuperar' then
    if c.purgada_en is not null then raise exception 'Esta cuenta ya fue anonimizada y no se puede recuperar'; end if;
    if c.eliminado_en is null then raise exception 'La cuenta no está de baja'; end if;
    update perfiles set eliminado_en = null, activo = true, estado_motivo = null, estado_cambiado_en = now(), estado_cambiado_por = adm where id = p_id;
    txt := 'Recuperó la cuenta de baja';
  else
    raise exception 'Acción no válida';
  end if;

  if p_accion in ('suspender', 'baja') and exists (select 1 from repartidores where perfil_id = p_id) then
    update repartidores set disponible = false where perfil_id = p_id;
    for ped in select id from pedidos where repartidor_id = p_id and estado in ('asignado', 'aceptado') loop
      perform soltar_pedido(ped.id, p_id, case p_accion when 'baja' then 'cuenta de baja' else 'cuenta suspendida' end);
    end loop;
    update jornadas set fin = now() where repartidor_id = p_id and fin is null;
  end if;

  insert into admin_actividad(admin_id, accion, objetivo, detalle, motivo) values (adm, txt, p_id, d, m);
end; $$;
