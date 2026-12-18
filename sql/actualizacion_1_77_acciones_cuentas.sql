-- RapidOU · actualización 1.77 · Gestión de cuentas, etapa 2 (acciones con motivo, notas, actividad)
-- NO borra datos. Aditivo: columnas nuevas, 1 tabla nueva y funciones nuevas (create or replace).
-- Permisos: ver notas/actividad = cualquier administrador (grupo 'consulta');
--           suspender, reactivar, dar de baja, recuperar y añadir notas = administrador y coordinador (grupo 'operacion').
-- Atención solo consulta.

-- 1) Motivo en el registro de actividad y estado visible en la cuenta
alter table public.admin_actividad add column if not exists motivo text;
alter table public.perfiles add column if not exists estado_motivo text;
alter table public.perfiles add column if not exists estado_cambiado_en timestamptz;
alter table public.perfiles add column if not exists estado_cambiado_por uuid;

-- 2) Notas internas (solo accesibles mediante funciones; RLS activada y sin políticas)
create table if not exists public.cuenta_notas (
  id bigserial primary key,
  perfil_id uuid not null references public.perfiles(id),
  autor_id uuid,
  texto text not null check (length(trim(texto)) between 1 and 1000),
  creada_en timestamptz not null default now()
);
create index if not exists cuenta_notas_perfil_idx on public.cuenta_notas(perfil_id, creada_en desc);
alter table public.cuenta_notas enable row level security;
revoke all on public.cuenta_notas from anon, authenticated;

-- 3) Cambio de estado con motivo y registro. Acciones: suspender, reactivar, baja, recuperar
create or replace function public.admin_cuenta_estado(p_id uuid, p_accion text, p_motivo text default null, p_detalle text default null)
returns void
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  adm uuid := auth.uid();
  c record;
  m text := nullif(trim(coalesce(p_motivo, '')), '');
  d text := nullif(trim(coalesce(p_detalle, '')), '');
  ped record;
  txt text;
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

  -- Al suspender o dar de baja a un repartidor: sale de línea, suelta sus pedidos y cierra la jornada (igual que admin_set_activo)
  if p_accion in ('suspender', 'baja') and exists (select 1 from repartidores where perfil_id = p_id) then
    update repartidores set disponible = false where perfil_id = p_id;
    for ped in select id from pedidos where repartidor_id = p_id and estado in ('asignado', 'aceptado') loop
      perform soltar_pedido(ped.id, p_id, case p_accion when 'baja' then 'cuenta de baja' else 'cuenta suspendida' end);
    end loop;
    update jornadas set fin = now() where repartidor_id = p_id and fin is null;
  end if;

  insert into admin_actividad(admin_id, accion, objetivo, detalle, motivo) values (adm, txt, p_id, d, m);
end;
$$;

-- 4) Notas internas
create or replace function public.admin_cuenta_notas(p_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
begin
  if not es_admin_grupo('consulta') then raise exception 'Solo para administradores'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', n.id, 'texto', n.texto, 'autor', u.email, 'creada_en', n.creada_en) order by n.creada_en desc)
                   from cuenta_notas n left join auth.users u on u.id = n.autor_id where n.perfil_id = p_id), '[]'::jsonb);
end;
$$;

create or replace function public.admin_cuenta_nota_add(p_id uuid, p_texto text)
returns void
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if not es_admin_grupo('operacion') then raise exception 'No tienes permiso para esta acción'; end if;
  if not exists (select 1 from perfiles where id = p_id) then raise exception 'Cuenta no encontrada'; end if;
  if length(trim(coalesce(p_texto, ''))) = 0 then raise exception 'La nota está vacía'; end if;
  insert into cuenta_notas(perfil_id, autor_id, texto) values (p_id, auth.uid(), left(trim(p_texto), 1000));
  insert into admin_actividad(admin_id, accion, objetivo, detalle) values (auth.uid(), 'Añadió una nota interna', p_id, null);
end;
$$;

-- 5) Actividad de una cuenta (lo que los administradores han hecho sobre ella)
create or replace function public.admin_cuenta_actividad(p_id uuid, p_limite integer default 30)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
begin
  if not es_admin_grupo('consulta') then raise exception 'Solo para administradores'; end if;
  return coalesce((select jsonb_agg(t) from (
    select a.en, a.accion, a.motivo, a.detalle, u.email as admin
      from admin_actividad a left join auth.users u on u.id = a.admin_id
     where a.objetivo = p_id order by a.en desc limit least(p_limite, 100)) t), '[]'::jsonb);
end;
$$;

-- 6) La lista de cuentas devuelve también el motivo y la fecha del último cambio de estado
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
        case when p.eliminado_en is not null then 5 when p.estado_cuenta = 'pendiente' then 1
             when not p.activo then 4 else 3 end as orden
      from perfiles p
      join auth.users u on u.id = p.id
      left join restaurantes rs on rs.perfil_id = p.id
      left join repartidores rp on rp.perfil_id = p.id
    ) t), '[]'::jsonb);
end;
$$;

-- 7) Permisos de ejecución (solo usuarios con sesión; dentro, cada función comprueba el rol)
revoke all on function public.admin_cuenta_estado(uuid, text, text, text) from public, anon;
revoke all on function public.admin_cuenta_notas(uuid) from public, anon;
revoke all on function public.admin_cuenta_nota_add(uuid, text) from public, anon;
revoke all on function public.admin_cuenta_actividad(uuid, integer) from public, anon;
grant execute on function public.admin_cuenta_estado(uuid, text, text, text) to authenticated;
grant execute on function public.admin_cuenta_notas(uuid) to authenticated;
grant execute on function public.admin_cuenta_nota_add(uuid, text) to authenticated;
grant execute on function public.admin_cuenta_actividad(uuid, integer) to authenticated;

-- 8) Conservar el historial: se detiene el borrado automático de bajas a los 30 días.
--    (La función purgar_cuentas_eliminadas se conserva por si se decide anonimizar más adelante.)
--    Reversible: select cron.alter_job((select jobid from cron.job where jobname='purgar-cuentas-eliminadas'), active := true);
select cron.alter_job((select jobid from cron.job where jobname = 'purgar-cuentas-eliminadas'), active := false);
