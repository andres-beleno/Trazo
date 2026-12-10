-- =====================================================================
-- Trazo v2 · 14 · Requisiciones de ejemplo: una en cada estado
-- Sirven para explicar cómo funciona cada estado. Van con número 9001 en
-- adelante (no gastan la numeración real), en el proyecto
-- «DEMO · Cómo funciona cada estado» y marcadas es_demo: no aparecen en
-- «Le toca a usted» ni cuentan en indicadores.
-- Para borrarlas:  delete from public.requisiciones where es_demo;
--                  delete from public.proyectos where nombre like 'DEMO ·%';
-- Se puede correr más de una vez (borra y vuelve a crear las de ejemplo).
-- =====================================================================
do $$
declare uid uuid; pid bigint; prov1 bigint; prov2 bigint; rid bigint; n int := 9000;
        hoy date := current_date;
  -- estado, descripción, qué significa (justificación), área, tipo, días desde que se pidió
  d jsonb := '[
   ["solicitada","Verificando inventario: Almacén revisa si hay en bodega","Estado 1 · VERIFICANDO INVENTARIO. Le toca a Almacén. Revisa ítem por ítem cuánto hay en bodega: lo que hay se despacha (compra evitada) y solo lo que falta pasa a Compras. Si todo está en bodega, salta directo a «Por entregar».","Mantenimiento","Bien",1],
   ["en_compras","En Compras: se cotiza lo que no había en bodega","Estado 2 · EN COMPRAS. Le toca a Compras. Ajusta precios, registra las cotizaciones que pide el valor (1, 2 o 3) y la envía a validación. Desde aquí puede devolverla a inventario o al solicitante.","Taller Banasan","Bien",2],
   ["por_validar","Por validar: el validador aprueba según el valor","Estado 3 · POR VALIDAR. Le toca al validador del nivel que corresponde al valor (N1 menos de $2 M, N2 menos de $10 M, N3 desde $10 M). Aprueba, rechaza o la devuelve a Compras, a inventario o al solicitante.","Ingeniería","Bien",3],
   ["por_emitir_oc","Por emitir OC: Compras hace la orden en SIIGO","Estado 4 · POR EMITIR OC. Le toca a Compras. Elige el proveedor (ordenado por AHP y cotización), hace la OC en SIIGO con los datos que Trazo deja listos y registra aquí el número, la fecha de entrega y el PDF.","Mantenimiento","Bien",4],
   ["por_facturar","Por facturar: Facturación carga la factura","Estado 5 · POR FACTURAR. Le toca a Facturación. Carga el PDF o la foto de la factura del proveedor y registra número, fecha y valor. Si la OC tiene un error, la devuelve a «Por emitir OC».","Patio Masser Solutions","Bien",6],
   ["por_recibir","Por recibir: Almacén recibe lo comprado","Estado 6 · POR RECIBIR. Le toca a Almacén. Recibe contra la OC: conforme o no conforme, FDS si hay químicos y la garantía si el proveedor la dio. Lo recibido entra al kárdex. Puede devolverla a Facturación o a la OC.","SST","Bien",9],
   ["por_entregar","Por entregar: el solicitante confirma que recibió","Estado 7 · POR ENTREGAR. Le toca al solicitante (o a Almacén). Confirma que tiene en sus manos lo pedido y con eso se cierra. Si la recepción estuvo mal, Almacén la devuelve a «Por recibir».","Operaciones Marítimas (Granel)","Bien",11],
   ["entregada","Entregada: requisición cerrada","Estado 8 · ENTREGADA. Cerrada. Queda el historial completo para auditoría (RUC) y cuenta en los indicadores y en el punto de reorden.","Mantenimiento","Bien",15],
   ["devuelta_solicitante","Devuelta al solicitante: hay algo que corregir","Estado · DEVUELTA AL SOLICITANTE. Le toca al solicitante. Lee el motivo, corrige y la reenvía: vuelve al paso desde donde se la devolvieron.","Taller Banasan","Servicio",3],
   ["rechazada","Rechazada: el validador decidió no comprarla","Estado · RECHAZADA. Un validador decidió no comprar. Queda cerrada con el motivo en el historial.","Administración","Servicio en sitio",5],
   ["anulada","Anulada: ya no se necesita","Estado · ANULADA. Se canceló (por ejemplo, ya no se necesita). Si algo había salido de bodega, vuelve al inventario.","Almacén","Bien",4]
  ]';
  x jsonb; e public.trazo_estado; f date; i int := 0;
begin
  select p.id into uid from public.perfiles p where lower(p.email) = 'compras@massersolutions.com';
  if uid is null then select user_id into uid from public.usuarios_roles where rol = 'admin' limit 1; end if;
  if uid is null then raise exception 'No hay un usuario administrador para registrar los ejemplos'; end if;
  select id into prov1 from public.proveedores where activo order by id limit 1;
  select id into prov2 from public.proveedores where activo and id <> prov1 order by id limit 1;

  perform set_config('trazo.flujo', 'on', true);
  delete from public.requisiciones where es_demo;
  insert into public.proyectos (nombre, centro_costo, cliente, empresa, lugar_entrega, descripcion, estado, aprobado_en, motivo, solicitado_por)
  values ('DEMO · Cómo funciona cada estado', 'DEMO', 'Masser Solutions', 'Masser Solutions', 'Patio Masser Solutions',
          'Requisiciones de ejemplo para explicar los estados. Se pueden borrar.', 'aprobado', now(), 'Ejemplo', uid)
  on conflict do nothing;
  select id into pid from public.proyectos where nombre = 'DEMO · Cómo funciona cada estado';

  for x in select * from jsonb_array_elements(d) loop
    i := i + 1; e := (x->>0)::public.trazo_estado; f := hoy - (x->>5)::int;
    insert into public.requisiciones (numero, solicitante_id, empresa, area, centro_costo, tipo, descripcion, justificacion,
                                      fecha_solicitud, fecha_necesaria, io, ssta, estado, proyecto_id, lugar_entrega,
                                      existencia_al_pedir, es_demo, creado_en, solicitante_externo)
    values (n + i, uid, 'Masser Solutions', x->>3, 'DEMO ' || i, x->>4, 'DEMO · ' || (x->>1), x->>2,
            f, f + 10, case when i in (3, 6) then 2 else 1 end, case when i = 6 then 2 else 1 end, 'solicitada', pid, 'Patio Masser Solutions',
            'poco', true, f::timestamptz + interval '8 hours', 'Ejemplo de Trazo')
    returning id into rid;
    update public.historial set fecha = f::timestamptz + interval '8 hours' where requisicion_id = rid;
    insert into public.requisicion_items (requisicion_id, descripcion, cantidad, unidad, especificacion, precio_estimado, proveedor_sugerido)
    values (rid, 'Guantes de vaqueta', 12, 'Par', 'Talla 9, con refuerzo', 18000, null),
           (rid, 'Disco de corte 4-1/2"', 25, 'Unidad', 'Para acero, 1 mm', 4800, 'Agofer'),
           (rid, case when x->>4 = 'Bien' then 'Soldadura 7018 x 1/8' else 'Servicio de mantenimiento' end,
            case when x->>4 = 'Bien' then 10 else 1 end, case when x->>4 = 'Bien' then 'Kg' else 'Servicio' end, null,
            case when x->>4 = 'Bien' then 17000 else 850000 end, null);
    if e = 'solicitada' then continue; end if;

    -- 1 → 2: Almacén verifica (despacha los guantes de bodega en el papel; no mueve kárdex)
    update public.requisicion_items set cant_inventario = case when descripcion like 'Guantes%' then 4 else 0 end,
           cant_compra = cantidad - case when descripcion like 'Guantes%' then 4 else 0 end where requisicion_id = rid;
    insert into public.historial (requisicion_id, de_estado, a_estado, accion, comentario, fecha)
    values (rid, 'solicitada', 'en_compras', 'Despacho parcial desde inventario; pasa a Compras solo lo que falta', 'Ejemplo: 4 pares de guantes salieron de bodega', f::timestamptz + interval '1 day');
    if e = 'devuelta_solicitante' then
      update public.requisiciones set estado = e, estado_retorno = 'en_compras' where id = rid;
      insert into public.historial (requisicion_id, de_estado, a_estado, accion, comentario, fecha)
      values (rid, 'en_compras', e, 'Devuelta para corrección', 'Ejemplo: falta la referencia exacta del servicio y el equipo al que va', f::timestamptz + interval '2 days');
      continue;
    end if;
    if e = 'anulada' then
      update public.requisiciones set estado = e where id = rid;
      insert into public.historial (requisicion_id, de_estado, a_estado, accion, comentario, fecha)
      values (rid, 'en_compras', e, 'Anulada', 'Ejemplo: el área consiguió el material en otra sede', f::timestamptz + interval '2 days');
      continue;
    end if;
    if e = 'en_compras' then update public.requisiciones set estado = e where id = rid; continue; end if;

    -- 2 → 3: Compras cotiza y envía a validación
    update public.requisiciones set valor_compra = (select sum(cant_compra * precio_estimado) from public.requisicion_items where requisicion_id = rid),
           nivel_requerido = 1, cotizaciones_requeridas = 1 where id = rid;
    insert into public.cotizaciones (requisicion_id, proveedor_id, valor_total, plazo_entrega_dias, observacion)
    select rid, prov1, valor_compra, 5, 'Cotización de ejemplo' from public.requisiciones where id = rid;
    if prov2 is not null then
      insert into public.cotizaciones (requisicion_id, proveedor_id, valor_total, plazo_entrega_dias, observacion)
      select rid, prov2, round(valor_compra * 1.08), 8, 'Cotización de ejemplo' from public.requisiciones where id = rid;
    end if;
    insert into public.historial (requisicion_id, de_estado, a_estado, accion, comentario, fecha)
    values (rid, 'en_compras', 'por_validar', 'Enviada a validación (nivel 1)', 'Ejemplo', f::timestamptz + interval '2 days');
    if e = 'por_validar' then update public.requisiciones set estado = e where id = rid; continue; end if;
    if e = 'rechazada' then
      update public.requisiciones set estado = e where id = rid;
      insert into public.historial (requisicion_id, de_estado, a_estado, accion, comentario, fecha)
      values (rid, 'por_validar', e, 'Rechazada', 'Ejemplo: se aplaza al próximo trimestre', f::timestamptz + interval '3 days');
      continue;
    end if;
    insert into public.historial (requisicion_id, de_estado, a_estado, accion, comentario, fecha)
    values (rid, 'por_validar', 'por_emitir_oc', 'Validada', 'Ejemplo', f::timestamptz + interval '3 days');
    if e = 'por_emitir_oc' then update public.requisiciones set estado = e where id = rid; continue; end if;

    -- 4 → 5: OC en SIIGO
    update public.requisiciones set proveedor_id = prov1, oc_numero = 'OC-DEMO-' || (n + i), oc_fecha = f + 3, fecha_compromiso = f + 8 where id = rid;
    insert into public.historial (requisicion_id, de_estado, a_estado, accion, comentario, fecha)
    values (rid, 'por_emitir_oc', 'por_facturar', 'OC OC-DEMO-' || (n + i) || ' registrada (SIIGO)', 'Ejemplo', f::timestamptz + interval '3 days 4 hours');
    if e = 'por_facturar' then update public.requisiciones set estado = e where id = rid; continue; end if;

    -- 5 → 6: factura
    update public.requisiciones set factura_numero = 'FE-DEMO-' || (n + i), factura_fecha = f + 4, factura_valor = valor_compra where id = rid;
    insert into public.historial (requisicion_id, de_estado, a_estado, accion, comentario, fecha)
    values (rid, 'por_facturar', 'por_recibir', 'Factura FE-DEMO-' || (n + i) || ' registrada', 'Ejemplo', f::timestamptz + interval '4 days');
    if e = 'por_recibir' then update public.requisiciones set estado = e where id = rid; continue; end if;

    -- 6 → 7: recepción
    insert into public.historial (requisicion_id, de_estado, a_estado, accion, comentario, fecha)
    values (rid, 'por_recibir', 'por_entregar', 'Recibida conforme a tiempo', 'Ejemplo', f::timestamptz + interval '7 days');
    if e = 'por_entregar' then update public.requisiciones set estado = e where id = rid; continue; end if;

    -- 7 → 8: entregada
    update public.requisiciones set estado = 'entregada', entregada_en = f::timestamptz + interval '8 days' where id = rid;
    insert into public.historial (requisicion_id, de_estado, a_estado, accion, comentario, fecha)
    values (rid, 'por_entregar', 'entregada', 'Solicitante confirmó que recibió', 'Ejemplo', f::timestamptz + interval '8 days');
  end loop;
end $$;

select numero, estado, descripcion from public.requisiciones where es_demo order by numero;
