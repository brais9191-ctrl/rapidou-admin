-- Vuelta atrás de 1_80: restaura asignar_pedido a la copia guardada (lote 1_80) y quita funciones de equidad.
-- La tabla config_equidad se deja (inofensiva); para borrarla: drop table config_equidad;
do $mig$
declare d text;
begin
  select definicion into d from admin_funciones_respaldo where lote = '1_80' and proname = 'asignar_pedido' order by id limit 1;
  if d is null then raise exception 'No hay copia 1_80 de asignar_pedido: no se cambia nada'; end if;
  execute d;
end $mig$;
drop function if exists admin_equidad_estado();
drop function if exists admin_equidad_set(text, numeric);
drop function if exists margen_equidad_m();
drop function if exists modo_reparto();
drop function if exists presion_reparto();
drop function if exists pedidos_turno_rep(uuid);
drop function if exists inicio_turno_reparto();
drop function if exists equidad_param(text);
