-- Vuelta atrás de 1_90: restaura las 3 funciones anteriores y quita las nuevas.
-- (las columnas es_lider y archivado_en se dejan: son inofensivas. Antes, restaurar las flotas archivadas si se quiere que vuelvan a verse:
--  update grupos_repartidores set archivado_en = null where archivado_en is not null;)
create or replace function admin_grupos_lista() returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not es_admin_grupo('operacion') then raise exception 'Solo para administradores'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', g.id, 'nombre', g.nombre, 'activo', g.activo,
      'miembros', coalesce((select jsonb_agg(jsonb_build_object('id', m.repartidor_id, 'nombre', trim(coalesce(p.nombre, '') || ' ' || coalesce(p.apellido, '')),
                   'en_linea', r.disponible and p.activo) order by p.nombre)
                 from grupo_repartidores_miembros m join perfiles p on p.id = m.repartidor_id join repartidores r on r.perfil_id = m.repartidor_id
                where m.grupo_id = g.id), '[]'::jsonb),
      'locales', coalesce((select jsonb_agg(jsonb_build_object('id', l.restaurante_id, 'nombre', coalesce(rs.nombre_local, 'Local')) order by rs.nombre_local)
                 from grupo_repartidores_locales l left join restaurantes rs on rs.perfil_id = l.restaurante_id where l.grupo_id = g.id), '[]'::jsonb))
    order by g.activo desc, g.nombre) from grupos_repartidores g), '[]'::jsonb);
end; $$;

create or replace function admin_grupos_de_local(p_local uuid) returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not es_admin_grupo('operacion') then raise exception 'Solo para administradores'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', g.id, 'nombre', g.nombre, 'activo', g.activo,
      'miembros', (select count(*) from grupo_repartidores_miembros m where m.grupo_id = g.id)) order by g.nombre)
    from grupos_repartidores g join grupo_repartidores_locales l on l.grupo_id = g.id where l.restaurante_id = p_local), '[]'::jsonb);
end; $$;

create or replace function admin_grupo_guardar(p_id bigint, p_nombre text, p_activo boolean default true) returns bigint
language plpgsql security definer set search_path = public as $$
declare nuevo bigint;
begin
  if not tiene_permiso('prioridad_fijos') then raise exception 'No tienes permiso para gestionar grupos'; end if;
  if length(trim(coalesce(p_nombre, ''))) < 2 then raise exception 'Ponle un nombre al grupo'; end if;
  if p_id is null then
    insert into grupos_repartidores (nombre, activo, creado_por) values (trim(p_nombre), coalesce(p_activo, true), auth.uid()) returning id into nuevo;
    perform log_admin('Creó un grupo de repartidores', null, trim(p_nombre));
    return nuevo;
  end if;
  update grupos_repartidores set nombre = trim(p_nombre), activo = coalesce(p_activo, true) where id = p_id;
  if not found then raise exception 'Ese grupo no existe'; end if;
  perform log_admin('Editó un grupo de repartidores', null, trim(p_nombre) || case when coalesce(p_activo, true) then '' else ' (pausado)' end);
  return p_id;
exception when unique_violation then raise exception 'Ya hay un grupo con ese nombre';
end; $$;

drop function if exists admin_grupo_set_lider(bigint, uuid, boolean);
drop function if exists admin_grupo_archivar(bigint, boolean);
