-- Vuelta atrás de 1_92: restaura marcar_recogido, marcar_entregado y admin_repartidores_lista (copia en admin_funciones_respaldo, lote 1_92)
-- y quita las funciones nuevas. La tabla gps_alertas y la columna gps_simulado_en se dejan (inofensivas; para borrarlas: drop table gps_alertas; alter table repartidores drop column gps_simulado_en;).
do $$ declare r record; begin
  for r in select definicion from admin_funciones_respaldo where lote = '1_92' order by id loop execute r.definicion; end loop;
end $$;
drop function if exists reportar_ubicacion(double precision, double precision, boolean, double precision);
drop function if exists admin_gps_revisar(uuid);
