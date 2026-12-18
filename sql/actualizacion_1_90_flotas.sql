-- 1_90 · Flotas (antes «Grupos»): líder de flota + archivar/restaurar en vez de borrar (18 dic 2026). Maqueta C elegida por Brais.
-- Todo con create or replace / if not exists. VUELTA ATRÁS: actualizacion_1_90_VUELTA_ATRAS.sql
-- Qué hace:
--  1) grupo_repartidores_miembros.es_lider (máx. 2 líderes por flota). Solo informativo: NO cambia la asignación de pedidos
--     ni la app (la bandeja del líder sigue aparcada).
--  2) grupos_repartidores.archivado_en: archivar = pausar (activo=false) + marcar fecha. Así es_fijo_de_local y el informe de
--     equidad (que ya exigen g.activo) NO se tocan. Restaurar = reactivar. Eliminar definitivo (admin_grupo_eliminar) sigue existiendo
--     pero el panel nuevo ya no lo usa.
--  3) Funciones nuevas: admin_grupo_set_lider, admin_grupo_archivar. Ampliadas: admin_grupos_lista (es_lider, archivado_en),
--     admin_grupos_de_local (oculta archivadas), admin_grupo_guardar (una flota archivada no se reactiva editándola).
-- Permiso: el de siempre (tiene_permiso('prioridad_fijos'): administrador principal, o coordinador si se lo activan).

alter table grupo_repartidores_miembros add column if not exists es_lider boolean not null default false;
alter table grupos_repartidores add column if not exists archivado_en timestamptz;

-- Copia de las funciones que cambian (para la vuelta atrás)
insert into admin_funciones_respaldo (proname, oid_func, definicion, lote)
  select p.proname, p.oid, pg_get_functiondef(p.oid), '1_90' from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname in ('admin_grupos_lista', 'admin_grupos_de_local', 'admin_grupo_guardar') and p.prokind = 'f';

create or replace function admin_grupos_lista() returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not es_admin_grupo('operacion') then raise exception 'Solo para administradores'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', g.id, 'nombre', g.nombre, 'activo', g.activo, 'archivado_en', g.archivado_en,
      'miembros', coalesce((select jsonb_agg(jsonb_build_object('id', m.repartidor_id, 'nombre', trim(coalesce(p.nombre, '') || ' ' || coalesce(p.apellido, '')),
                   'en_linea', r.disponible and p.activo, 'es_lider', m.es_lider) order by m.es_lider desc, p.nombre)
                 from grupo_repartidores_miembros m join perfiles p on p.id = m.repartidor_id join repartidores r on r.perfil_id = m.repartidor_id
                where m.grupo_id = g.id), '[]'::jsonb),
      'locales', coalesce((select jsonb_agg(jsonb_build_object('id', l.restaurante_id, 'nombre', coalesce(rs.nombre_local, 'Local')) order by rs.nombre_local)
                 from grupo_repartidores_locales l left join restaurantes rs on rs.perfil_id = l.restaurante_id where l.grupo_id = g.id), '[]'::jsonb))
    order by (g.archivado_en is not null), g.activo desc, g.nombre) from grupos_repartidores g), '[]'::jsonb);
end; $$;

create or replace function admin_grupos_de_local(p_local uuid) returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not es_admin_grupo('operacion') then raise exception 'Solo para administradores'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', g.id, 'nombre', g.nombre, 'activo', g.activo,
      'miembros', (select count(*) from grupo_repartidores_miembros m where m.grupo_id = g.id)) order by g.nombre)
    from grupos_repartidores g join grupo_repartidores_locales l on l.grupo_id = g.id
   where l.restaurante_id = p_local and g.archivado_en is null), '[]'::jsonb);
end; $$;

create or replace function admin_grupo_guardar(p_id bigint, p_nombre text, p_activo boolean default true) returns bigint
language plpgsql security definer set search_path = public as $$
declare nuevo bigint; arch timestamptz;
begin
  if not tiene_permiso('prioridad_fijos') then raise exception 'No tienes permiso para gestionar flotas'; end if;
  if length(trim(coalesce(p_nombre, ''))) < 2 then raise exception 'Ponle un nombre a la flota'; end if;
  if p_id is null then
    insert into grupos_repartidores (nombre, activo, creado_por) values (trim(p_nombre), coalesce(p_activo, true), auth.uid()) returning id into nuevo;
    perform log_admin('Creó una flota de repartidores', null, trim(p_nombre));
    return nuevo;
  end if;
  select archivado_en into arch from grupos_repartidores where id = p_id;
  if not found then raise exception 'Esa flota no existe'; end if;
  -- Una flota archivada solo puede renombrarse; para reactivarla hay que restaurarla
  update grupos_repartidores set nombre = trim(p_nombre), activo = case when arch is not null then false else coalesce(p_activo, true) end where id = p_id;
  perform log_admin('Editó una flota de repartidores', null, trim(p_nombre) || case when arch is not null or not coalesce(p_activo, true) then ' (pausada)' else '' end);
  return p_id;
exception when unique_violation then raise exception 'Ya hay una flota con ese nombre';
end; $$;

create or replace function admin_grupo_set_lider(p_grupo bigint, p_rep uuid, p_lider boolean) returns void
language plpgsql security definer set search_path = public as $$
declare nom text;
begin
  if not tiene_permiso('prioridad_fijos') then raise exception 'No tienes permiso para gestionar flotas'; end if;
  select nombre into nom from grupos_repartidores where id = p_grupo;
  if nom is null then raise exception 'Esa flota no existe'; end if;
  if not exists (select 1 from grupo_repartidores_miembros where grupo_id = p_grupo and repartidor_id = p_rep) then
    raise exception 'Ese repartidor no está en la flota'; end if;
  if coalesce(p_lider, true) then
    if (select count(*) from grupo_repartidores_miembros where grupo_id = p_grupo and es_lider and repartidor_id <> p_rep) >= 2 then
      raise exception 'Una flota admite como máximo 2 líderes'; end if;
    update grupo_repartidores_miembros set es_lider = true where grupo_id = p_grupo and repartidor_id = p_rep;
    perform log_admin('Nombró líder de flota', p_rep, nom);
  else
    update grupo_repartidores_miembros set es_lider = false where grupo_id = p_grupo and repartidor_id = p_rep;
    perform log_admin('Quitó el liderazgo de flota', p_rep, nom);
  end if;
end; $$;

create or replace function admin_grupo_archivar(p_grupo bigint, p_archivar boolean) returns void
language plpgsql security definer set search_path = public as $$
declare nom text;
begin
  if not tiene_permiso('prioridad_fijos') then raise exception 'No tienes permiso para gestionar flotas'; end if;
  if coalesce(p_archivar, true) then
    update grupos_repartidores set activo = false, archivado_en = now() where id = p_grupo returning nombre into nom;
    if nom is null then raise exception 'Esa flota no existe'; end if;
    perform log_admin('Archivó una flota de repartidores', null, nom);
  else
    update grupos_repartidores set activo = true, archivado_en = null where id = p_grupo returning nombre into nom;
    if nom is null then raise exception 'Esa flota no existe'; end if;
    perform log_admin('Restauró una flota de repartidores', null, nom);
  end if;
end; $$;

revoke all on function admin_grupo_set_lider(bigint, uuid, boolean) from public;
revoke all on function admin_grupo_archivar(bigint, boolean) from public;
grant execute on function admin_grupo_set_lider(bigint, uuid, boolean) to authenticated;
grant execute on function admin_grupo_archivar(bigint, boolean) to authenticated;
