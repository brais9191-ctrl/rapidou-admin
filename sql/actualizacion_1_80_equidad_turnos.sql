-- 1_80: reparto equitativo por turnos con modo según carga (Tranquilo / Normal / Punta). Opción B de Brais (16 dic).
-- Cambia asignar_pedido (reescrita a partir de la versión VIVA: 1_74 y 1_73 incluidas) + tabla de parámetros + 3 funciones de panel.
-- Copia de la versión anterior en admin_funciones_respaldo (lote 1_80). Vuelta atrás: actualizacion_1_80_VUELTA_ATRAS.sql.
-- La app NO cambia. El repartidor no ve nada de esto.

-- 1) Parámetros editables (solo por funciones del panel; sin acceso directo)
create table if not exists config_equidad (
  clave text primary key,
  valor numeric not null,
  descripcion text not null,
  actualizado_en timestamptz not null default now()
);
alter table config_equidad enable row level security;
revoke all on config_equidad from anon, authenticated;
insert into config_equidad (clave, valor, descripcion) values
  ('modo',            0,    'Modo: 0 automático, 1 siempre justo (tranquilo), 2 siempre rápido (punta)'),
  ('umbral_normal',   0.7,  'Presión a partir de la cual el modo pasa de Tranquilo a Normal'),
  ('umbral_punta',    1.5,  'Presión a partir de la cual el modo pasa a Punta'),
  ('margen_tranquilo',1000, 'Metros extra de distancia que se toleran para respetar el turno (Tranquilo)'),
  ('margen_normal',   500,  'Metros extra tolerados (Normal)'),
  ('margen_punta',    150,  'Metros extra tolerados (Punta)'),
  ('cuenta_por_turno',1,    '1 = el reparto justo se cuenta por turno (comida/cena); 0 = por día entero'),
  ('comida_inicio',   12,   'Hora de inicio del turno de comida (Madrid)'),
  ('cena_inicio',     19,   'Hora de inicio del turno de cena (Madrid)'),
  ('punta_caduca_s',  30,   'En Punta, segundos tras los que el pedido deja de dar preferencia a fijos/prioritarios'),
  ('cuota_nuevo_pct', 50,   '% de la media de pedidos del turno que cuenta ya un repartidor recién conectado')
on conflict (clave) do nothing;

create or replace function equidad_param(p_clave text) returns numeric
language sql stable security definer set search_path to 'public' as
$$ select valor from config_equidad where clave = p_clave $$;

-- 2) Presión de carga = pedidos sin recoger (solicitado/asignado/aceptado) ÷ repartidores conectados (disponible, con GPS <10 min)
create or replace function presion_reparto() returns numeric
language sql stable security definer set search_path to 'public' as
$$ select round(
     (select count(*) from pedidos p where p.estado in ('solicitado', 'asignado', 'aceptado') and not p.es_prueba and not es_demo(p.restaurante_id))::numeric
     / greatest(1, (select count(*) from repartidores r
                     where r.disponible and tiene_acceso(r.perfil_id) and not es_demo(r.perfil_id)
                       and r.ubicacion_en >= now() - interval '10 minutes')), 2) $$;

-- 3) Modo vigente y margen de distancia
create or replace function modo_reparto() returns text
language sql stable security definer set search_path to 'public' as
$$ select case equidad_param('modo')::int
            when 1 then 'tranquilo'
            when 2 then 'punta'
            else case when presion_reparto() >= equidad_param('umbral_punta') then 'punta'
                      when presion_reparto() >= equidad_param('umbral_normal') then 'normal'
                      else 'tranquilo' end
          end $$;

create or replace function margen_equidad_m() returns double precision
language sql stable security definer set search_path to 'public' as
$$ select equidad_param('margen_' || modo_reparto())::double precision $$;

-- 4) Inicio del turno actual (Madrid): comida, cena o inicio del día; o el día entero si cuenta_por_turno = 0
create or replace function inicio_turno_reparto() returns timestamptz
language sql stable security definer set search_path to 'public' as
$$ select (date_trunc('day', now() at time zone 'Europe/Madrid')
          + make_interval(hours => case
              when equidad_param('cuenta_por_turno') = 0 then 0
              when extract(hour from now() at time zone 'Europe/Madrid') >= equidad_param('cena_inicio') then equidad_param('cena_inicio')::int
              when extract(hour from now() at time zone 'Europe/Madrid') >= equidad_param('comida_inicio') then equidad_param('comida_inicio')::int
              else 0 end)) at time zone 'Europe/Madrid' $$;

-- 5) Pedidos aceptados por el repartidor en el turno actual (rechazar o no responder NO cuenta ni hace perder el turno)
create or replace function pedidos_turno_rep(p_rep uuid) returns integer
language sql stable security definer set search_path to 'public' as
$$ select count(*)::int from pedidos p
    where p.repartidor_id = p_rep and not p.es_prueba and p.aceptado_en >= inicio_turno_reparto() $$;

-- 6) Copia de la versión viva de asignar_pedido
insert into admin_funciones_respaldo (proname, oid_func, definicion, lote)
select 'asignar_pedido', 'public.asignar_pedido(bigint)'::regprocedure::oid, pg_get_functiondef('public.asignar_pedido(bigint)'::regprocedure), '1_80'
 where not exists (select 1 from admin_funciones_respaldo where lote = '1_80' and proname = 'asignar_pedido');

-- 7) asignar_pedido con turno justo. Se conserva todo lo anterior (agrupar, máx. 2 pedidos, rechazos 5 min / pausa 2 min,
--    nivel fijo/prioridad solo a ≤1.500 m con GPS <10 min, demo separado). Cambia el desempate:
--    agrupar > nivel > carga > (dentro del margen de distancia del mejor de su nivel: menos pedidos del turno, más tiempo sin oferta) > cercanía.
create or replace function public.asignar_pedido(p_pedido bigint)
 returns uuid language plpgsql security definer set search_path to 'public' as $function$
declare
  elegido uuid; rest uuid; listo timestamptz; solicitado timestamptz; rlat double precision; rlng double precision; mejor_libre double precision;
  rest_demo boolean; margen double precision; modo text; piso integer; sin_pref boolean;
begin
  select restaurante_id, listo_en, solicitado_en into rest, listo, solicitado from pedidos where id = p_pedido and estado = 'solicitado'
    for update skip locked;
  if rest is null then return null; end if;
  select lat, lng into rlat, rlng from restaurantes where perfil_id = rest;
  rest_demo := es_demo(rest);

  modo := modo_reparto();
  margen := equidad_param('margen_' || modo)::double precision;
  -- En Punta la preferencia de fijos/prioritarios caduca: tras N s sin repartidor, la oferta se abre a todos por igual
  sin_pref := modo = 'punta' and solicitado is not null and solicitado < now() - make_interval(secs => equidad_param('punta_caduca_s')::double precision);
  -- Cuota mínima del recién conectado: % de la media de pedidos del turno de los conectados
  select floor(coalesce(avg(pedidos_turno_rep(r.perfil_id)), 0) * equidad_param('cuota_nuevo_pct') / 100)::int into piso
    from repartidores r where r.disponible and tiene_acceso(r.perfil_id) and es_demo(r.perfil_id) = rest_demo
     and r.ubicacion_en >= now() - interval '10 minutes';

  select min(distancia_m(r.lat, r.lng, rlat, rlng)) into mejor_libre
    from repartidores r
   where r.disponible and tiene_acceso(r.perfil_id) and rlat is not null and r.lat is not null
     and es_demo(r.perfil_id) = rest_demo
     and r.ubicacion_en >= now() - interval '10 minutes'
     and not exists (select 1 from pedidos p where p.repartidor_id = r.perfil_id and p.estado in ('asignado', 'aceptado', 'recogido'))
     and not exists (select 1 from pedido_rechazos x where x.pedido_id = p_pedido and x.repartidor_id = r.perfil_id and x.en > now() - interval '5 minutes')
     and not exists (select 1 from pedido_rechazos w where w.repartidor_id = r.perfil_id and w.motivo = 'rechazado' and w.en > now() - interval '2 minutes');

  with cand as (
    select r.perfil_id,
           puede_agrupar(r.perfil_id, rest, listo, rlat, rlng, mejor_libre) agrupa,
           case when sin_pref then 2
                when es_fijo_de_local(r.perfil_id, rest) and rlat is not null and r.lat is not null
                      and r.ubicacion_en >= now() - interval '10 minutes' and distancia_m(r.lat, r.lng, rlat, rlng) <= 1500 then 0
                when tiene_prioridad_vigente(r.perfil_id, rest) and rlat is not null and r.lat is not null
                      and r.ubicacion_en >= now() - interval '10 minutes' and distancia_m(r.lat, r.lng, rlat, rlng) <= 1500 then 1
                else 2 end nivel,
           (select count(*) from pedidos p where p.repartidor_id = r.perfil_id and p.estado in ('asignado', 'aceptado', 'recogido')) carga,
           case when rlat is not null and r.lat is not null and r.ubicacion_en >= now() - interval '10 minutes'
                then distancia_m(r.lat, r.lng, rlat, rlng) else 1e9 end dist,
           greatest(pedidos_turno_rep(r.perfil_id), piso) en_turno,
           coalesce((select max(p.asignado_en) from pedidos p where p.repartidor_id = r.perfil_id and not p.es_prueba), '-infinity'::timestamptz) ultima
      from repartidores r
     where r.disponible
       and tiene_acceso(r.perfil_id)
       and es_demo(r.perfil_id) = rest_demo
       and (select count(*) from pedidos p where p.repartidor_id = r.perfil_id and p.estado in ('asignado', 'aceptado', 'recogido')) < 2
       and not exists (select 1 from pedido_rechazos x where x.pedido_id = p_pedido and x.repartidor_id = r.perfil_id and x.en > now() - interval '5 minutes')
       and not exists (select 1 from pedido_rechazos w where w.repartidor_id = r.perfil_id and w.motivo = 'rechazado' and w.en > now() - interval '2 minutes')
       and (puede_agrupar(r.perfil_id, rest, listo, rlat, rlng, mejor_libre)
            or not (listo is not null and listo > now() + interval '10 minutes'
                    and exists (select 1 from pedidos p where p.repartidor_id = r.perfil_id and p.estado in ('asignado', 'aceptado')
                                   and p.listo_en > now() + interval '10 minutes')))
  ), mejor as (
    select nivel, min(dist) md from cand group by nivel
  )
  select r.perfil_id into elegido
    from repartidores r
    join cand c on c.perfil_id = r.perfil_id
    join mejor m on m.nivel = c.nivel
   order by c.agrupa desc,
            c.nivel asc,
            c.carga asc,
            (c.dist <= m.md + margen) desc,                                        -- dentro del margen de distancia del mejor de su nivel
            case when c.dist <= m.md + margen then c.en_turno end asc nulls last,  -- ahí manda el turno: menos pedidos del turno
            case when c.dist <= m.md + margen then c.ultima end asc nulls last,    -- y más tiempo sin recibir oferta
            c.dist asc,                                                            -- fuera del margen (o empate): el más cercano
            exists (select 1 from pedidos p where p.repartidor_id = r.perfil_id and p.restaurante_id = rest
                     and p.estado in ('asignado', 'aceptado', 'recogido')) desc,
            r.ubicacion_en desc nulls last
   limit 1
   for update of r skip locked;

  if elegido is null then return null; end if;
  update pedidos set repartidor_id = elegido, estado = 'asignado', asignado_en = now(), sin_repartidor_en = null
   where id = p_pedido and estado = 'solicitado';
  if not found then return null; end if;
  return elegido;
end $function$;

-- 8) Funciones del panel (Sistema → Equidad)
-- 8a) Lee parámetros + modo actual + cola de turnos (solo lectura; cualquier admin)
create or replace function admin_equidad_estado() returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare res jsonb;
begin
  if not es_admin_grupo('consulta') then raise exception 'Solo para administradores'; end if;
  select jsonb_build_object(
    'modo', modo_reparto(),
    'presion', presion_reparto(),
    'margen_m', margen_equidad_m(),
    'turno_desde', inicio_turno_reparto(),
    'parametros', (select jsonb_object_agg(clave, jsonb_build_object('valor', valor, 'descripcion', descripcion)) from config_equidad),
    'cola', coalesce((select jsonb_agg(f order by f.nivel, f.en_turno, f.ultima nulls first) from (
        select pf.id repartidor_id, trim(coalesce(pf.nombre, '') || ' ' || coalesce(pf.apellido, '')) nombre,
               case when tiene_prioridad_vigente(r.perfil_id, null) then 1 else 2 end nivel,
               exists (select 1 from restaurante_repartidores_fijos x where x.repartidor_id = r.perfil_id and x.revocado_en is null and (x.hasta is null or x.hasta > now())) fijo,
               pedidos_turno_rep(r.perfil_id) en_turno,
               (select count(*) from pedidos p where p.repartidor_id = r.perfil_id and p.estado in ('asignado', 'aceptado', 'recogido')) carga,
               (select max(p.asignado_en) from pedidos p where p.repartidor_id = r.perfil_id and not p.es_prueba) ultima
          from repartidores r join perfiles pf on pf.id = r.perfil_id
         where r.disponible and tiene_acceso(r.perfil_id) and not es_demo(r.perfil_id)
           and r.ubicacion_en >= now() - interval '10 minutes') f), '[]'::jsonb)
  ) into res;
  return res;
end $$;

-- 8b) Guarda un parámetro (solo rol Administrador; con rangos)
create or replace function admin_equidad_set(p_clave text, p_valor numeric) returns void
language plpgsql security definer set search_path to 'public' as $$
begin
  if not es_admin_grupo('sensible') then raise exception 'Solo para administradores'; end if;
  if not exists (select 1 from config_equidad where clave = p_clave) then raise exception 'Parámetro desconocido'; end if;
  if p_clave = 'modo' and p_valor not in (0, 1, 2) then raise exception 'Modo no válido'; end if;
  if p_clave like 'umbral_%' and (p_valor < 0.1 or p_valor > 10) then raise exception 'Umbral entre 0,1 y 10'; end if;
  if p_clave like 'margen_%' and (p_valor < 0 or p_valor > 3000) then raise exception 'Margen entre 0 y 3000 m'; end if;
  if p_clave = 'cuenta_por_turno' and p_valor not in (0, 1) then raise exception 'Valor 0 o 1'; end if;
  if p_clave like '%_inicio' and (p_valor < 0 or p_valor > 23 or p_valor <> floor(p_valor)) then raise exception 'Hora entre 0 y 23'; end if;
  if p_clave = 'punta_caduca_s' and (p_valor < 5 or p_valor > 300) then raise exception 'Entre 5 y 300 s'; end if;
  if p_clave = 'cuota_nuevo_pct' and (p_valor < 0 or p_valor > 100) then raise exception 'Entre 0 y 100'; end if;
  if p_clave = 'umbral_punta' and p_valor <= equidad_param('umbral_normal') then raise exception 'El umbral de Punta debe ser mayor que el de Normal'; end if;
  if p_clave = 'umbral_normal' and p_valor >= equidad_param('umbral_punta') then raise exception 'El umbral de Normal debe ser menor que el de Punta'; end if;
  update config_equidad set valor = p_valor, actualizado_en = now() where clave = p_clave;
  insert into admin_actividad (admin_id, accion, detalle)
    select auth.uid(), 'equidad_parametro', jsonb_build_object('clave', p_clave, 'valor', p_valor)::text;
end $$;

revoke all on function admin_equidad_estado(), admin_equidad_set(text, numeric) from public, anon;
grant execute on function admin_equidad_estado(), admin_equidad_set(text, numeric) to authenticated;
revoke all on function equidad_param(text), presion_reparto(), modo_reparto(), margen_equidad_m(), inicio_turno_reparto(), pedidos_turno_rep(uuid) from public, anon, authenticated;
