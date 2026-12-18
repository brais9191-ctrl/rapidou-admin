-- actualizacion_1_92: detectar y bloquear la ubicación simulada (GPS falso). Fase 1.
-- Qué hace:
--  · La app (1.54.0+77) avisa a reportar_ubicacion con p_simulada = true cuando Android marca la posición como simulada (Position.isMocked).
--  · Con posición simulada: NO se guarda lat/lng (no se cuela en prioridad ni asignación), se anota gps_simulado_en y se crea una alerta
--    (máx. una cada 10 min por repartidor) con el pedido en curso. Sin posición válida no se registran llegada ni alejamiento.
--  · marcar_recogido y marcar_entregado se niegan si hubo posición simulada en los últimos 5 min.
--  · Una posición real posterior quita el bloqueo al instante.
--  · Panel: admin_repartidores_lista añade gps_simulado_en, gps_pend y gps_alertas (últimas 10 en 30 días, con pedido y local);
--    admin_gps_revisar marca las alertas de un repartidor como revisadas (queda quién y cuándo).
-- No lo aplica nadie sin OK de Brais. Las apps antiguas siguen llamando a actualizar_ubicacion (sin detección): hay que subir la app mínima obligatoria.
-- Vuelta atrás: actualizacion_1_92_VUELTA_ATRAS.sql (restaura las 3 funciones desde admin_funciones_respaldo, lote 1_92).

alter table repartidores add column if not exists gps_simulado_en timestamptz;

create table if not exists gps_alertas (
  id bigserial primary key,
  repartidor_id uuid not null references perfiles(id) on delete cascade,
  tipo text not null default 'simulado',
  en timestamptz not null default now(),
  pedido_id bigint,
  lat double precision,
  lng double precision,
  precision_m double precision,
  revisada_en timestamptz,
  revisada_por uuid
);
create index if not exists gps_alertas_rep_en_idx on gps_alertas (repartidor_id, en desc);
alter table gps_alertas enable row level security;       -- sin políticas: solo se accede por las funciones de abajo
revoke all on gps_alertas from anon, authenticated;

-- Copia exacta de las funciones que cambian (para la vuelta atrás)
insert into admin_funciones_respaldo (proname, oid_func, definicion, lote)
  select p.proname, p.oid, pg_get_functiondef(p.oid), '1_92' from pg_proc p
   where p.pronamespace = 'public'::regnamespace
     and p.proname in ('marcar_recogido', 'marcar_entregado', 'admin_repartidores_lista') and p.prokind = 'f';

-- La app llama aquí en lugar de actualizar_ubicacion.
create or replace function reportar_ubicacion(p_lat double precision, p_lng double precision,
                                              p_simulada boolean default false, p_precision double precision default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not exists (select 1 from repartidores where perfil_id = auth.uid()) then return; end if;
  if coalesce(p_simulada, false) then
    update repartidores set gps_simulado_en = now() where perfil_id = auth.uid();
    begin
      if not exists (select 1 from gps_alertas where repartidor_id = auth.uid() and tipo = 'simulado' and en > now() - interval '10 minutes') then
        insert into gps_alertas (repartidor_id, tipo, pedido_id, lat, lng, precision_m)
        values (auth.uid(), 'simulado',
                (select x.id from pedidos x where x.repartidor_id = auth.uid() and x.estado in ('asignado', 'aceptado', 'recogido') order by x.id limit 1),
                p_lat, p_lng, p_precision);
      end if;
    exception when others then null;   -- un fallo al anotar nunca debe romper la app
    end;
    return;                              -- la posición simulada NO se guarda
  end if;
  update repartidores set gps_simulado_en = null where perfil_id = auth.uid() and gps_simulado_en is not null;
  perform actualizar_ubicacion(p_lat, p_lng);
end;
$$;
revoke all on function reportar_ubicacion(double precision, double precision, boolean, double precision) from public, anon;
grant execute on function reportar_ubicacion(double precision, double precision, boolean, double precision) to authenticated;

create or replace function marcar_recogido(p_pedido bigint)
returns void language plpgsql security definer set search_path = public as $$
declare
  rest uuid; ya_llego boolean;
  r_lat double precision; r_lng double precision;
  c_lat double precision; c_lng double precision; c_en timestamptz;
  metros double precision;
  fresca boolean; cerca boolean := true;
begin
  if exists (select 1 from repartidores where perfil_id = auth.uid() and gps_simulado_en >= now() - interval '5 minutes') then
    raise exception 'Ubicación simulada detectada. Desactiva la app de ubicación falsa para recoger y entregar';
  end if;
  select restaurante_id, (llegada_en is not null) into rest, ya_llego from pedidos
   where id = p_pedido and repartidor_id = auth.uid() and estado = 'aceptado';
  if rest is null then raise exception 'Primero acepta el pedido'; end if;

  select lat, lng, ubicacion_en into c_lat, c_lng, c_en from repartidores where perfil_id = auth.uid();
  fresca := c_lat is not null and c_en is not null and c_en >= now() - interval '5 minutes';

  select lat, lng into r_lat, r_lng from restaurantes where perfil_id = rest;
  if r_lat is not null and r_lng is not null then
    if fresca then
      metros := distancia_m(c_lat, c_lng, r_lat, r_lng);
      cerca := metros <= 80;
    else
      cerca := false;
    end if;
    if not cerca and not ya_llego then
      if not fresca then raise exception 'No podemos ver tu ubicación. Activa el GPS para recoger el pedido'; end if;
      raise exception 'Para recoger el pedido tienes que estar a menos de 80 m del local (estás a % m)', round(metros);
    end if;
  end if;

  update pedidos set estado = 'recogido', recogido_en = now(), llegada_en = coalesce(llegada_en, now()),
                     recogido_tarde = (r_lat is not null and not cerca),
                     recogido_lat = case when r_lat is not null and not cerca then r_lat when fresca then c_lat end,
                     recogido_lng = case when r_lat is not null and not cerca then r_lng when fresca then c_lng end
   where id = p_pedido and repartidor_id = auth.uid() and estado = 'aceptado';
  if not found then raise exception 'Primero acepta el pedido'; end if;
end;
$$;

create or replace function marcar_entregado(p_pedido bigint)
returns void language plpgsql security definer set search_path = public as $$
declare
  o_lat double precision; o_lng double precision; alej timestamptz;
  c_lat double precision; c_lng double precision; c_en timestamptz;
  metros double precision; fresca boolean; tarde boolean := false;
begin
  if exists (select 1 from repartidores where perfil_id = auth.uid() and gps_simulado_en >= now() - interval '5 minutes') then
    raise exception 'Ubicación simulada detectada. Desactiva la app de ubicación falsa para recoger y entregar';
  end if;
  select recogido_lat, recogido_lng, alejado_en into o_lat, o_lng, alej from pedidos
   where id = p_pedido and repartidor_id = auth.uid() and estado = 'recogido';
  if not found then raise exception 'Primero marca el pedido como recogido'; end if;

  if exists (select 1 from pedidos q, pedidos x
              where x.id = p_pedido and q.repartidor_id = x.repartidor_id and q.estado = 'recogido' and q.id <> x.id
                and (q.recogido_en < x.recogido_en or (q.recogido_en = x.recogido_en and q.id < x.id))) then
    raise exception 'Entrega primero el pedido anterior que llevas recogido';
  end if;

  select lat, lng, ubicacion_en into c_lat, c_lng, c_en from repartidores where perfil_id = auth.uid();
  fresca := c_lat is not null and c_en is not null and c_en >= now() - interval '5 minutes';

  if o_lat is not null and o_lng is not null then
    if fresca then metros := distancia_m(c_lat, c_lng, o_lat, o_lng); end if;
    if alej is null then
      if not fresca then raise exception 'No podemos ver tu ubicación. Activa el GPS para entregar el pedido'; end if;
      if metros < 20 then
        raise exception 'Para entregar tienes que haberte alejado al menos 20 m del local (llevas % m)', round(metros);
      end if;
    else
      tarde := (not fresca) or metros < 20;
    end if;
  end if;

  update pedidos set estado = 'entregado', entregado_en = now(), entregado_tarde = tarde,
                     entregado_lat = case when fresca then c_lat end, entregado_lng = case when fresca then c_lng end
   where id = p_pedido and repartidor_id = auth.uid() and estado = 'recogido';
  if not found then raise exception 'Primero marca el pedido como recogido'; end if;
  perform asignar_pendientes();
end;
$$;

-- Panel: lista de repartidores con 3 campos nuevos (gps_simulado_en, gps_pend, gps_alertas). El resto es igual.
create or replace function admin_repartidores_lista()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  hoy timestamptz := (date_trunc('day', now() at time zone 'Europe/Madrid') at time zone 'Europe/Madrid');
begin
  if not es_admin_grupo('operacion') then raise exception 'Solo para administradores'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', r.perfil_id, 'nombre', p.nombre, 'apellido', p.apellido, 'email', p.email, 'telefono', p.telefono,
      'dni', case when tiene_permiso('ver_documentos') then r.dni when r.dni is not null then '•••••••' end, 'moto', r.moto_modelo, 'matricula', r.matricula, 'activo', p.activo,
      'en_linea', r.disponible and p.activo,
      'lat', r.lat, 'lng', r.lng, 'ubicacion_en', r.ubicacion_en, 'foto_ruta', r.foto_ruta,
      'entregados_hoy', (select count(*) from pedidos x where x.repartidor_id = r.perfil_id and x.estado = 'entregado' and x.entregado_en >= hoy),
      'pedidos_en_curso', (select count(*) from pedidos x where x.repartidor_id = r.perfil_id and x.estado in ('asignado', 'aceptado', 'recogido')),
      'pedido_en_curso', (select x.estado from pedidos x where x.repartidor_id = r.perfil_id and x.estado in ('asignado', 'aceptado', 'recogido') limit 1),
      'estado_cuenta', p.estado_cuenta,
      'creado_en', p.creado_en,
      'docs_pendientes', (select count(*) from repartidor_docs d where d.perfil_id = r.perfil_id and d.estado = 'pendiente'),
      'docs_caducan', (select min(d.caduca) from repartidor_docs d where d.perfil_id = r.perfil_id and d.caduca is not null),
      'entregados_30d', (select count(*) from pedidos x where x.repartidor_id = r.perfil_id and x.estado = 'entregado' and x.entregado_en >= now() - interval '30 days'),
      'rechazos_30d', (select count(*) from pedido_rechazos z where z.repartidor_id = r.perfil_id and z.en >= now() - interval '30 days'
                          and coalesce(z.motivo,'') not in ('reasignado por administrador', 'cancelado por administrador')),
      'app_version', (select i.version from app_instalaciones i where i.perfil_id = r.perfil_id order by i.visto_en desc limit 1),
      'app_plataforma', (select i.plataforma from app_instalaciones i where i.perfil_id = r.perfil_id order by i.visto_en desc limit 1),
      'gps_simulado_en', r.gps_simulado_en,
      'gps_pend', (select count(*) from gps_alertas a where a.repartidor_id = r.perfil_id and a.revisada_en is null),
      'gps_alertas', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'en', t.en, 'pedido_id', t.pedido_id,
                         'restaurante', (select rs.nombre_local from pedidos pd join restaurantes rs on rs.perfil_id = pd.restaurante_id where pd.id = t.pedido_id),
                         'revisada', t.revisada_en is not null) order by t.en desc)
                       from (select * from gps_alertas a where a.repartidor_id = r.perfil_id and a.en >= now() - interval '30 days' order by a.en desc limit 10) t), '[]'::jsonb))
      order by p.activo desc, r.disponible desc, p.nombre)
      from repartidores r join perfiles p on p.id = r.perfil_id where p.eliminado_en is null), '[]'::jsonb);
end;
$$;

-- Marca como revisadas las alertas de un repartidor (guarda quién y cuándo).
create or replace function admin_gps_revisar(p_repartidor uuid)
returns integer language plpgsql security definer set search_path = public as $$
declare n integer;
begin
  if not es_admin_grupo('operacion') then raise exception 'Solo para administradores'; end if;
  update gps_alertas set revisada_en = now(), revisada_por = auth.uid() where repartidor_id = p_repartidor and revisada_en is null;
  get diagnostics n = row_count;
  return n;
end;
$$;
revoke all on function admin_gps_revisar(uuid) from public, anon;
grant execute on function admin_gps_revisar(uuid) to authenticated;
