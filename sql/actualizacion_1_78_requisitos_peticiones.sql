-- RapidOU · actualización 1.78 · Gestión de cuentas, etapa 3: requisitos por cuenta y peticiones de información (opción B)
-- Aditivo: 1 tabla nueva, funciones nuevas y ampliación de admin_gestion_cuentas. NO borra datos.
-- Los documentos siguen sin ser obligatorios para entrar en la app: esto solo ordena la revisión y las peticiones.
-- La persona recibe la petición como un aviso en la app (canal que ya existe) y sube el documento donde ya lo sube;
-- NO hace falta cambiar la app móvil ni subir versión.
-- Permisos: ver requisitos y decidir documentos = permiso 'ver_documentos' (el de siempre);
--           pedir información y cerrar peticiones = administrador y coordinador (grupo 'operacion').

create table if not exists public.cuenta_peticiones (
  id bigserial primary key,
  perfil_id uuid not null references public.perfiles(id),
  tipo text not null check (tipo in ('identidad','conducir','autonomo','seguro','circulacion','foto','documento','otra')),
  mensaje text,
  plazo date not null,
  creada_por uuid,
  creada_en timestamptz not null default now(),
  cerrada_en timestamptz
);
create index if not exists cuenta_peticiones_perfil_idx on public.cuenta_peticiones(perfil_id, creada_en desc);
alter table public.cuenta_peticiones enable row level security;
revoke all on public.cuenta_peticiones from anon, authenticated;

-- Estado derivado de una petición: cerrada | respondida (subió el documento después) | vencida | enviada
create or replace function public.peticion_estado(pt public.cuenta_peticiones)
returns text
language sql
stable
set search_path to 'public'
as $$
  select case
    when pt.cerrada_en is not null then 'cerrada'
    when pt.tipo in ('identidad','conducir','autonomo','seguro','circulacion')
         and exists (select 1 from repartidor_docs d where d.perfil_id = pt.perfil_id and d.tipo = pt.tipo and d.subido_en > pt.creada_en) then 'respondida'
    when pt.tipo = 'documento'
         and exists (select 1 from perfiles p where p.id = pt.perfil_id and p.doc_subido_en > pt.creada_en) then 'respondida'
    when pt.plazo < current_date then 'vencida'
    else 'enviada'
  end;
$$;
revoke all on function public.peticion_estado(public.cuenta_peticiones) from public, anon;

-- Etiqueta legible de cada requisito (para avisos y registro)
create or replace function public.requisito_nombre(p_tipo text)
returns text
language sql
immutable
as $$
  select case p_tipo
    when 'identidad' then 'DNI, NIE o pasaporte' when 'conducir' then 'Carné de conducir'
    when 'autonomo' then 'Alta de autónomo' when 'seguro' then 'Seguro de la moto'
    when 'circulacion' then 'Permiso de circulación' when 'foto' then 'Foto de perfil'
    when 'documento' then 'Documento de identidad' else 'Información' end;
$$;

-- Lista de requisitos de una cuenta con su situación
create or replace function public.admin_cuenta_requisitos(p_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  t text; reqs jsonb := '[]'::jsonb; r record; d record; sit text; rut text; sub timestamptz;
begin
  if not tiene_permiso('ver_documentos') then raise exception 'Solo para administradores'; end if;
  select tipo::text into t from perfiles where id = p_id;
  if t is null then raise exception 'Cuenta no encontrada'; end if;

  if t = 'repartidor' then
    for r in select unnest(array['identidad','conducir','autonomo','seguro','circulacion']) as tipo loop
      select * into d from repartidor_docs where perfil_id = p_id and tipo = r.tipo order by subido_en desc limit 1;
      if not found then sit := 'falta';
      elsif d.estado = 'rechazado' then sit := 'rechazado';
      elsif d.caduca is not null and d.caduca < current_date then sit := 'caducado';
      elsif d.estado = 'pendiente' then sit := 'por_revisar';
      elsif d.caduca is not null and d.caduca <= current_date + 30 then sit := 'caduca_pronto';
      else sit := 'aprobado'; end if;
      reqs := reqs || jsonb_build_array(jsonb_build_object('tipo', r.tipo, 'nombre', requisito_nombre(r.tipo), 'situacion', sit,
        'doc_id', d.id, 'ruta', d.ruta, 'caduca', d.caduca, 'motivo', d.motivo, 'subido_en', d.subido_en));
    end loop;
    select case when coalesce(foto_ruta,'') = '' then 'falta' when foto_estado = 'pendiente' then 'por_revisar' else 'aprobado' end
      into sit from repartidores where perfil_id = p_id;
    reqs := reqs || jsonb_build_array(jsonb_build_object('tipo','foto','nombre','Foto de perfil','situacion', coalesce(sit,'falta')));
  else
    select case when doc_ruta is null then 'falta' when doc_verificado_en is null then 'por_revisar' else 'aprobado' end,
           doc_ruta, doc_subido_en into sit, rut, sub from perfiles where id = p_id;
    reqs := reqs || jsonb_build_array(jsonb_build_object('tipo','documento','nombre','Documento de identidad','situacion', sit,
        'ruta', rut, 'subido_en', sub));
  end if;

  reqs := reqs || jsonb_build_array(jsonb_build_object('tipo','condiciones','nombre','Condiciones aceptadas',
        'situacion', case when (select acepta_condiciones_en from perfiles where id = p_id) is null then 'falta' else 'aprobado' end));

  return jsonb_build_object('requisitos', reqs,
    'peticiones', coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'tipo', x.tipo, 'nombre', requisito_nombre(x.tipo), 'plazo', x.plazo,
        'mensaje', x.mensaje, 'creada_en', x.creada_en, 'estado', peticion_estado(x)) order by x.creada_en desc)
      from cuenta_peticiones x where x.perfil_id = p_id and x.cerrada_en is null), '[]'::jsonb));
end;
$$;

-- Aprobar o rechazar un documento de repartidor, con motivo de plantilla; avisa a la persona si se rechaza
create or replace function public.admin_cuenta_doc_decidir(p_doc bigint, p_ok boolean, p_motivo text default null)
returns void
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  d record; m text := nullif(trim(coalesce(p_motivo,'')), ''); n text;
begin
  if not tiene_permiso('ver_documentos') then raise exception 'Solo para administradores'; end if;
  select * into d from repartidor_docs where id = p_doc;
  if not found then raise exception 'Documento no encontrado'; end if;
  if not p_ok and m is null then raise exception 'Indica el motivo del rechazo'; end if;
  n := requisito_nombre(d.tipo);
  update repartidor_docs set estado = case when p_ok then 'verificado' else 'rechazado' end, motivo = case when p_ok then null else m end where id = p_doc;
  update cuenta_peticiones set cerrada_en = now() where perfil_id = d.perfil_id and tipo = d.tipo and cerrada_en is null;
  insert into admin_actividad(admin_id, accion, objetivo, detalle, motivo)
    values (auth.uid(), case when p_ok then 'Aprobó el documento: ' else 'Rechazó el documento: ' end || n, d.perfil_id, null, m);
  if not p_ok then
    insert into avisos (destino, perfil_id, titulo, mensaje, caduca_en, importante, canal)
    values ('persona', d.perfil_id, 'Revisa tu documento: ' || n,
            'No hemos podido aceptar tu documento (' || n || '). Motivo: ' || m || '. Puedes volver a subirlo desde tu perfil.',
            now() + interval '30 days', true, 'app');
  end if;
end;
$$;

-- Pedir información o un documento: queda con plazo y seguimiento, y le llega un aviso en la app
create or replace function public.admin_cuenta_pedir(p_id uuid, p_tipo text, p_mensaje text default null, p_dias integer default 7)
returns void
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  pl date := current_date + greatest(1, least(coalesce(p_dias, 7), 60)); m text := nullif(trim(coalesce(p_mensaje,'')), ''); n text;
begin
  if not es_admin_grupo('operacion') then raise exception 'No tienes permiso para esta acción'; end if;
  if not exists (select 1 from perfiles where id = p_id) then raise exception 'Cuenta no encontrada'; end if;
  if p_tipo not in ('identidad','conducir','autonomo','seguro','circulacion','foto','documento','otra') then raise exception 'Tipo no válido'; end if;
  if p_tipo = 'otra' and m is null then raise exception 'Escribe qué información necesitas'; end if;
  if exists (select 1 from cuenta_peticiones where perfil_id = p_id and tipo = p_tipo and cerrada_en is null) then
    raise exception 'Ya hay una petición abierta de esto';
  end if;
  n := requisito_nombre(p_tipo);
  insert into cuenta_peticiones(perfil_id, tipo, mensaje, plazo, creada_por) values (p_id, p_tipo, m, pl, auth.uid());
  insert into avisos (destino, perfil_id, titulo, mensaje, caduca_en, importante, canal)
  values ('persona', p_id, 'Te falta: ' || n,
          coalesce(m, 'Necesitamos este documento para completar tu perfil: ' || n || '. Súbelo desde la app antes del ' || to_char(pl, 'DD/MM') || '.'),
          now() + interval '30 days', true, 'app');
  insert into admin_actividad(admin_id, accion, objetivo, detalle) values (auth.uid(), 'Pidió información: ' || n, p_id, m);
end;
$$;

create or replace function public.admin_cuenta_peticion_cerrar(p_id bigint)
returns void
language plpgsql
security definer
set search_path to 'public'
as $$
declare pid uuid;
begin
  if not es_admin_grupo('operacion') then raise exception 'No tienes permiso para esta acción'; end if;
  update cuenta_peticiones set cerrada_en = now() where id = p_id and cerrada_en is null returning perfil_id into pid;
  if pid is null then raise exception 'Petición no encontrada o ya cerrada'; end if;
  insert into admin_actividad(admin_id, accion, objetivo) values (auth.uid(), 'Dio por cerrada una petición de información', pid);
end;
$$;

-- admin_gestion_cuentas: añade contadores de peticiones y documentos que caducan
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
        p.estado_motivo, p.estado_cambiado_en,
        (select count(*) from cuenta_peticiones x where x.perfil_id = p.id and peticion_estado(x) = 'enviada') as peticiones_enviadas,
        (select count(*) from cuenta_peticiones x where x.perfil_id = p.id and peticion_estado(x) = 'vencida') as peticiones_vencidas,
        (select count(*) from cuenta_peticiones x where x.perfil_id = p.id and peticion_estado(x) = 'respondida') as peticiones_respondidas,
        (select count(*) from repartidor_docs dd where dd.perfil_id = p.id and dd.estado = 'verificado' and dd.caduca is not null and dd.caduca <= current_date + 30) as docs_caducan,
        case when p.eliminado_en is not null then 5 when p.estado_cuenta = 'pendiente' then 1
             when not p.activo then 4 else 3 end as orden
      from perfiles p
      join auth.users u on u.id = p.id
      left join restaurantes rs on rs.perfil_id = p.id
      left join repartidores rp on rp.perfil_id = p.id
    ) t), '[]'::jsonb);
end;
$$;

revoke all on function public.admin_cuenta_requisitos(uuid) from public, anon;
revoke all on function public.admin_cuenta_doc_decidir(bigint, boolean, text) from public, anon;
revoke all on function public.admin_cuenta_pedir(uuid, text, text, integer) from public, anon;
revoke all on function public.admin_cuenta_peticion_cerrar(bigint) from public, anon;
grant execute on function public.admin_cuenta_requisitos(uuid) to authenticated;
grant execute on function public.admin_cuenta_doc_decidir(bigint, boolean, text) to authenticated;
grant execute on function public.admin_cuenta_pedir(uuid, text, text, integer) to authenticated;
grant execute on function public.admin_cuenta_peticion_cerrar(bigint) to authenticated;
