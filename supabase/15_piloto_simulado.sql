-- =====================================================================
-- Trazo v2 · 15 · Prueba piloto con requisiciones SIMULADAS
-- 17 requisiciones de ejemplo (REQ-9001 a REQ-9017) que recorren todos los
-- estados y secciones: proyectos (aprobados y uno por aprobar), químicos con
-- FDS, importación con tránsito, varias cotizaciones y niveles de validación,
-- ítems de otro proyecto, devoluciones a pasos anteriores, garantía con
-- reclamo, punto de reorden, rechazada y anulada.
--
-- · Van marcadas es_demo: no aparecen en «Le toca a usted» ni en indicadores.
--   Se ven en Requisiciones → filtro «Ejemplos de cada estado (DEMO)».
-- · No mueven el kárdex ni gastan la numeración real.
-- · Reemplaza los ejemplos del archivo 14 (borra y vuelve a crear).
-- Para borrar TODO lo simulado:
--   delete from public.requisiciones where es_demo;
--   delete from public.proyectos where nombre like 'PILOTO ·%' or nombre like 'DEMO ·%';
-- =====================================================================

-- Garantías y reclamos saben si son de una requisición de ejemplo (para no avisar en Inicio)
create or replace view public.v_garantias with (security_invoker = true) as
select g.id, g.requisicion_id, r.numero, r.descripcion as requisicion, r.area, r.proyecto, r.solicitante_id,
       g.item_id, g.descripcion, g.serial, g.meses, g.desde, g.hasta, g.condiciones, g.proveedor_id,
       (select razon_social from public.proveedores p where p.id = g.proveedor_id) as proveedor,
       g.hasta - current_date as dias_restantes,
       case when g.hasta < current_date then 'vencida'
            when g.hasta - current_date <= coalesce(cfg('gar_aviso'), 30) then 'por_vencer'
            else 'vigente' end as estado,
       (select count(*) from public.reclamos_garantia c where c.garantia_id = g.id)::int as reclamos,
       (select count(*) from public.reclamos_garantia c where c.garantia_id = g.id and c.estado in ('abierto','enviado','en_revision'))::int as reclamos_abiertos,
       g.creado_en, r.es_demo
from public.garantias g join public.requisiciones r on r.id = g.requisicion_id;
grant select on public.v_garantias to authenticated;

create or replace view public.v_reclamos with (security_invoker = true) as
select c.*, g.descripcion, g.serial, g.hasta, r.numero, r.descripcion as requisicion, r.solicitante_id,
       (select razon_social from public.proveedores p where p.id = c.proveedor_id) as proveedor,
       round(extract(epoch from (coalesce(c.cerrado_en, now()) - c.abierto_en)) / 86400.0, 1) as dias_abierto,
       r.es_demo
from public.reclamos_garantia c join public.garantias g on g.id = c.garantia_id join public.requisiciones r on r.id = c.requisicion_id;
grant select on public.v_reclamos to authenticated;

-- ayudas de esta carga (solo existen mientras corre el archivo)
create or replace function pg_temp.req(p_num int, p_desc text, p_area text, p_tipo text, p_io int, p_ss int, p_hace int, p_nec int,
                                       p_proy bigint, p_sol uuid, p_quien text, p_just text, p_cc text, p_existencia text default 'poco')
returns bigint language plpgsql as $$
declare rid bigint;
begin
  insert into public.requisiciones (numero, solicitante_id, solicitante_externo, empresa, area, centro_costo, tipo, descripcion, justificacion,
                                    fecha_solicitud, fecha_necesaria, io, ssta, estado, proyecto_id, existencia_al_pedir, es_demo, creado_en)
  values (p_num, p_sol, p_quien, 'Masser Solutions', p_area, p_cc, p_tipo, p_desc, p_just,
          current_date - p_hace, current_date - p_hace + p_nec, p_io, p_ss, 'solicitada', p_proy, p_existencia, true,
          (current_date - p_hace)::timestamptz + interval '7 hours 40 minutes')
  returning id into rid;
  update public.historial set fecha = (current_date - p_hace)::timestamptz + interval '7 hours 40 minutes' where requisicion_id = rid;
  return rid;
end $$;
create or replace function pg_temp.it(p_req bigint, p_desc text, p_cant numeric, p_uni text, p_precio numeric, p_esp text default null,
                                      p_prov text default null, p_quim boolean default false, p_inv numeric default null, p_dura int default null, p_proy bigint default null)
returns bigint language plpgsql as $$
declare i bigint;
begin
  insert into public.requisicion_items (requisicion_id, descripcion, cantidad, unidad, precio_estimado, especificacion, proveedor_sugerido, es_quimico,
                                        cant_inventario, cant_compra, dias_duracion, proyecto_id)
  values (p_req, p_desc, p_cant, p_uni, p_precio, p_esp, p_prov, p_quim, p_inv, case when p_inv is null then null else p_cant - p_inv end, p_dura, p_proy)
  returning id into i;
  return i;
end $$;
-- p_dh: horas después de la creación
create or replace function pg_temp.h(p_req bigint, p_de public.trazo_estado, p_a public.trazo_estado, p_acc text, p_com text, p_dh numeric)
returns void language sql as $$
  insert into public.historial (requisicion_id, de_estado, a_estado, accion, comentario, fecha)
  select p_req, p_de, p_a, p_acc, p_com, r.creado_en + make_interval(secs => p_dh * 3600) from public.requisiciones r where r.id = p_req $$;
create or replace function pg_temp.est(p_req bigint, p_estado public.trazo_estado, p_extra text default null)
returns void language plpgsql as $$
begin
  update public.requisiciones set estado = p_estado where id = p_req;
  if p_extra is not null then execute format('update public.requisiciones set %s where id = %s', p_extra, p_req); end if;
end $$;
create or replace function pg_temp.validar(p_req bigint, p_cot1 bigint, p_cot2 bigint, p_cot3 bigint, p_dh numeric)
returns void language plpgsql as $$
declare v numeric; n int; c int;
begin
  select coalesce(sum(coalesce(cant_compra, cantidad) * precio_estimado), 0) into v from public.requisicion_items where requisicion_id = p_req;
  n := case when v >= 10000000 then 3 when v >= 2000000 then 2 else 1 end;
  c := case when v >= 5000000 then 3 when v >= 1000000 then 2 else 1 end;
  update public.requisiciones set valor_compra = v, nivel_requerido = n, cotizaciones_requeridas = c where id = p_req;
  insert into public.cotizaciones (requisicion_id, proveedor_id, valor_total, plazo_entrega_dias, observacion)
  select p_req, x.p, round(v * x.f), x.d, 'Cotización simulada'
  from (values (p_cot1, 1.0, 5), (p_cot2, 1.07, 8), (p_cot3, 1.12, 4)) x(p, f, d)
  where x.p is not null and (x.f = 1.0 or c >= 2) and (x.f < 1.1 or c >= 3);
  perform pg_temp.h(p_req, 'en_compras', 'por_validar', 'Enviada a validación (nivel ' || n || ', ' || c || ' cotización' || case when c > 1 then 'es' else '' end || ')', null, p_dh);
end $$;

do $$
declare uid uuid; pv1 bigint; pv2 bigint; pv3 bigint; pf bigint; pm bigint; pb bigint; r bigint; i bigint; g bigint; c bigint;
begin
  select p.id into uid from public.perfiles p where lower(p.email) = 'compras@massersolutions.com';
  if uid is null then select user_id into uid from public.usuarios_roles where rol = 'admin' limit 1; end if;
  if uid is null then raise exception 'No hay un usuario administrador para registrar los ejemplos'; end if;
  -- proveedores para las cotizaciones y OC (los tres primeros activos)
  select id into pv1 from public.proveedores where activo order by id limit 1;
  select id into pv2 from public.proveedores where activo and id <> pv1 order by id limit 1;
  select id into pv3 from public.proveedores where activo and id not in (pv1, pv2) order by id limit 1;

  perform set_config('trazo.flujo', 'on', true);
  delete from public.requisiciones where es_demo;
  delete from public.proyectos p where (p.nombre like 'PILOTO ·%' or p.nombre like 'DEMO ·%')
    and not exists (select 1 from public.requisiciones x where x.proyecto_id = p.id);

  insert into public.proyectos (nombre, centro_costo, cliente, empresa, lugar_entrega, descripcion, estado, aprobado_en, motivo, solicitado_por) values
   ('PILOTO · Mantenimiento flota de tractocamiones', 'SIM-101', 'Masser Solutions', 'Masser Solutions', 'Taller Masser', 'Proyecto simulado para la prueba piloto', 'aprobado', now(), null, uid),
   ('PILOTO · Plataforma muelle 2', 'SIM-102', 'Puerto (simulado)', 'Masser Solutions', 'Muelle 2', 'Proyecto simulado para la prueba piloto', 'aprobado', now(), null, uid),
   ('PILOTO · Bodega nueva Banasan', null, 'Banasan', 'Banasan', 'Patio Banasan', 'Proyecto simulado: está por aprobar para mostrar la aprobación con centro de costo', 'pendiente', null, null, uid)
  on conflict do nothing;
  select id into pf from public.proyectos where nombre = 'PILOTO · Mantenimiento flota de tractocamiones';
  select id into pm from public.proyectos where nombre = 'PILOTO · Plataforma muelle 2';
  select id into pb from public.proyectos where nombre = 'PILOTO · Bodega nueva Banasan';

  -- ===== 1. VERIFICANDO INVENTARIO (le toca a Almacén) ==========================
  r := pg_temp.req(9001, 'Filtros y aceite para mantenimiento preventivo del tractocamión 08', 'Mantenimiento', 'Bien', 2, 2, 0, 6, pf, uid,
       'Mecánico de turno (simulado)', 'Mantenimiento de 10.000 km. Incluye aceite: requiere FDS.', 'TZV 950', 'poco');
  perform pg_temp.it(r, 'Filtro de aceite', 2, 'Unidad', 48000, 'Fleetguard LF9009', 'Repuestos Diesel');
  perform pg_temp.it(r, 'Filtro de combustible', 2, 'Unidad', 62000, 'Fleetguard FS1000', 'Repuestos Diesel');
  perform pg_temp.it(r, 'Aceite motor 15W40', 4, 'Galón', 95000, 'Mobil Delvac', null, true, null, 90);

  r := pg_temp.req(9002, 'Guantes y monogafas para la cuadrilla de patio', 'SST', 'Bien', 1, 3, 0, 5, pf, uid,
       'Coordinador SST (simulado)', 'Reposición de EPP: seguridad crítica (SSTA 3).', 'Patio', 'agotado');
  perform pg_temp.it(r, 'Guantes de vaqueta', 12, 'Par', 18000, 'Talla 9', null, false, null, 30);
  perform pg_temp.it(r, 'Monogafas claras', 12, 'Unidad', 9500, 'ANSI Z87', null, false, null, 60);

  -- ===== 2. EN COMPRAS (le toca a Compras) ======================================
  r := pg_temp.req(9003, 'Repuestos de frenos para tractocamión 12', 'Mantenimiento', 'Bien', 2, 2, 2, 8, pf, uid,
       'Jefe de taller (simulado)', 'Riesgo de parada: pastillas al límite.', 'WCU 322', 'poco');
  perform pg_temp.it(r, 'Pastillas de freno', 4, 'Juego', 210000, 'Eje delantero', 'Repuestos Diesel', false, 1);
  perform pg_temp.it(r, 'Líquido de frenos DOT 4', 2, 'Litro', 38000, null, null, true, 0);
  perform pg_temp.h(r, 'solicitada', 'en_compras', 'Despacho parcial desde inventario; pasa a Compras solo lo que falta', 'Simulado: 1 juego de pastillas salió de bodega · Compra evitada: $210.000', 20);
  perform pg_temp.est(r, 'en_compras');

  r := pg_temp.req(9004, 'Rodamientos SKF importados para la grúa del muelle', 'Ingeniería', 'Bien', 2, 1, 1, 40, pm, uid,
       'Ingeniero de proyecto (simulado)', 'Solo se consiguen en Alemania: tránsito de 45 días.', 'Grúa 2', 'con_tiempo');
  perform pg_temp.it(r, 'Rodamiento SKF 6310', 4, 'Unidad', 380000, 'Original SKF', 'Proveedor en Alemania', false, 0);
  perform pg_temp.it(r, 'Retenedor 50x72', 4, 'Unidad', 45000, null, null, false, 0);
  update public.requisiciones set origen = 'importacion', dias_transito = 45 where id = r;   -- margen negativo → P1
  perform pg_temp.h(r, 'solicitada', 'en_compras', 'Sin existencias: pasa a Compras', null, 6);
  perform pg_temp.est(r, 'en_compras');

  -- ===== 3. POR VALIDAR (le toca al validador del nivel) =========================
  r := pg_temp.req(9005, 'Lámina y perfilería para la plataforma del muelle 2', 'Ingeniería', 'Bien', 1, 1, 4, 20, pm, uid,
       'Líder de diseño y presupuesto (simulado)', 'Fabricación de la plataforma. Un ítem es para el mantenimiento de la flota.', 'Plataforma A', 'con_tiempo');
  update public.requisiciones set lugar_entrega = 'Patio ASETPOR' where id = r;
  perform pg_temp.it(r, 'Viga IPE 240 x 6 m', 6, 'Unidad', 699960, null, 'Stecker / Agofer', false, 0);
  perform pg_temp.it(r, 'Lámina A36 1/2" 4x8', 3, 'Unidad', 980000, 'HR', 'Chiveras', false, 0);
  perform pg_temp.it(r, 'Soldadura 7018 x 1/8', 20, 'Kg', 17000, null, 'Agofer', false, 0);
  perform pg_temp.it(r, 'Disco flap 4-1/2"', 25, 'Unidad', 4800, null, 'Agofer', false, 0, null, pf);   -- va a otro proyecto
  perform pg_temp.h(r, 'solicitada', 'en_compras', 'Sin existencias: pasa a Compras', null, 5);
  perform pg_temp.validar(r, pv1, pv2, pv3, 30);
  perform pg_temp.est(r, 'por_validar');

  r := pg_temp.req(9006, 'Servicio de grúa telescópica para montaje de vigas', 'Operaciones Marítimas (Granel)', 'Servicio en sitio', 3, 2, 3, 4, pm, uid,
       'Supervisor de muelle (simulado)', 'Operación detenida sin el montaje: siempre P1.', 'Muelle 2', 'agotado');
  perform pg_temp.it(r, 'Servicio de grúa 50 t (jornada)', 3, 'Servicio', 4200000, 'Con operador certificado', 'Grúas del Caribe (simulado)', false, 0);
  perform pg_temp.h(r, 'solicitada', 'en_compras', 'Sin existencias: pasa a Compras', 'Es un servicio: no aplica bodega', 2);
  perform pg_temp.validar(r, pv1, pv2, pv3, 10);
  perform pg_temp.est(r, 'por_validar');

  -- ===== 4. POR EMITIR OC (Compras hace la OC en SIIGO) =========================
  r := pg_temp.req(9007, 'Pintura epóxica y thinner para la plataforma', 'Ingeniería', 'Bien', 1, 2, 6, 15, pm, uid,
       'Líder de diseño y presupuesto (simulado)', 'Recubrimiento de la plataforma. Químicos: requieren FDS al recibir.', 'Plataforma A', 'con_tiempo');
  perform pg_temp.it(r, 'Pintura epóxica gris', 6, 'Galón', 185000, 'Dos componentes', 'Pintusan', true, 0);
  perform pg_temp.it(r, 'Thinner epóxico', 4, 'Galón', 62000, null, 'Pintusan', true, 0);
  perform pg_temp.h(r, 'solicitada', 'en_compras', 'Sin existencias: pasa a Compras', null, 4);
  perform pg_temp.validar(r, pv2, pv1, null, 26);
  perform pg_temp.h(r, 'por_validar', 'por_emitir_oc', 'Validada', 'Simulado: aprobado por el jefe del área', 40);
  perform pg_temp.est(r, 'por_emitir_oc');

  -- Devuelta desde Facturación a la OC (ejemplo de «echar para atrás»)
  r := pg_temp.req(9008, 'Mangueras hidráulicas para el cargador frontal', 'Mantenimiento', 'Bien', 2, 1, 7, 9, pf, uid,
       'Jefe de taller (simulado)', 'Fuga en el circuito hidráulico.', 'Cargador 3', 'poco');
  perform pg_temp.it(r, 'Manguera hidráulica 1/2" (tramo armado)', 6, 'Unidad', 135000, 'Con terminales JIC', 'Tornillería y Mangueras', false, 0);
  perform pg_temp.h(r, 'solicitada', 'en_compras', 'Sin existencias: pasa a Compras', null, 3);
  perform pg_temp.validar(r, pv3, pv1, null, 20);
  perform pg_temp.h(r, 'por_validar', 'por_emitir_oc', 'Validada', null, 28);
  perform pg_temp.h(r, 'por_emitir_oc', 'por_facturar', 'OC OC-PIL-9008 registrada (SIIGO)', null, 34);
  perform pg_temp.h(r, 'por_facturar', 'por_emitir_oc', 'Devuelta a un paso anterior (se deshizo: OC OC-PIL-9008)', 'Simulado: la factura llegó a nombre de otro NIT; hay que corregir la OC en SIIGO', 60);
  perform pg_temp.est(r, 'por_emitir_oc');

  -- ===== 5. POR FACTURAR (Facturación carga la factura) ==========================
  r := pg_temp.req(9009, 'Baterías para dos tractocamiones', 'Mantenimiento', 'Bien', 2, 1, 8, 10, pf, uid,
       'Mecánico de turno (simulado)', 'No arrancan en frío.', 'TZV 951', 'agotado');
  perform pg_temp.it(r, 'Batería 4D 1100 A', 2, 'Unidad', 980000, '12 V', 'Baterías Ferrocarril', false, 0);
  perform pg_temp.h(r, 'solicitada', 'en_compras', 'Sin existencias: pasa a Compras', null, 2);
  perform pg_temp.validar(r, pv1, pv2, null, 18);
  perform pg_temp.h(r, 'por_validar', 'por_emitir_oc', 'Validada', null, 26);
  perform pg_temp.h(r, 'por_emitir_oc', 'por_facturar', 'OC OC-PIL-9009 registrada (SIIGO) · proveedor apto', null, 30);
  perform pg_temp.est(r, 'por_facturar', format('proveedor_id = %s, oc_numero = %L, oc_fecha = current_date - 7, fecha_compromiso = current_date - 2', pv1, 'OC-PIL-9009'));

  -- ===== 6. POR RECIBIR (Almacén recibe: químicos → FDS; garantía) ================
  r := pg_temp.req(9010, 'Grasa y aceite hidráulico para la flota', 'Mantenimiento', 'Bien', 1, 2, 10, 12, pf, uid,
       'Jefe de taller (simulado)', 'Consumo del mes. Químicos: al recibir se exige la FDS en español.', 'Flota', 'poco');
  perform pg_temp.it(r, 'Grasa de litio EP2', 3, 'Balde', 190000, '18 kg', 'Lubricantes del Caribe', true, 0, 30);
  perform pg_temp.it(r, 'Aceite hidráulico ISO 68', 2, 'Tanque', 1150000, '55 gal', 'Lubricantes del Caribe', true, 0);
  perform pg_temp.h(r, 'solicitada', 'en_compras', 'Sin existencias: pasa a Compras', null, 4);
  perform pg_temp.validar(r, pv2, pv1, pv3, 20);
  perform pg_temp.h(r, 'por_validar', 'por_emitir_oc', 'Validada', null, 30);
  perform pg_temp.h(r, 'por_emitir_oc', 'por_facturar', 'OC OC-PIL-9010 registrada (SIIGO)', null, 36);
  perform pg_temp.h(r, 'por_facturar', 'por_recibir', 'Factura FE-PIL-9010 registrada', null, 120);
  perform pg_temp.est(r, 'por_recibir', format('proveedor_id = %s, oc_numero = %L, oc_fecha = current_date - 8, fecha_compromiso = current_date + 1, factura_numero = %L, factura_fecha = current_date - 4, factura_valor = valor_compra', pv2, 'OC-PIL-9010', 'FE-PIL-9010'));

  r := pg_temp.req(9011, 'Compresor de aire para el taller', 'Mantenimiento', 'Bien', 1, 1, 12, 14, pf, uid,
       'Jefe de taller (simulado)', 'El compresor actual no sostiene la presión. Trae garantía de 12 meses.', 'Taller', 'con_tiempo');
  perform pg_temp.it(r, 'Compresor de aire 5 HP 300 L', 1, 'Unidad', 6800000, 'Trifásico', null, false, 0);
  perform pg_temp.h(r, 'solicitada', 'en_compras', 'Sin existencias: pasa a Compras', null, 3);
  perform pg_temp.validar(r, pv3, pv1, pv2, 26);
  perform pg_temp.h(r, 'por_validar', 'por_emitir_oc', 'Validada', 'Simulado: nivel 2, gerente de operaciones', 50);
  perform pg_temp.h(r, 'por_emitir_oc', 'por_facturar', 'OC OC-PIL-9011 registrada (SIIGO)', null, 56);
  perform pg_temp.h(r, 'por_facturar', 'por_recibir', 'Factura FE-PIL-9011 registrada', null, 150);
  perform pg_temp.est(r, 'por_recibir', format('proveedor_id = %s, oc_numero = %L, oc_fecha = current_date - 10, fecha_compromiso = current_date, factura_numero = %L, factura_fecha = current_date - 5, factura_valor = valor_compra', pv3, 'OC-PIL-9011', 'FE-PIL-9011'));

  -- ===== 7. POR ENTREGAR (el solicitante confirma) ==============================
  r := pg_temp.req(9012, 'Cinta de señalización y conos para el patio', 'SST', 'Bien', 1, 2, 9, 10, pf, uid,
       'Coordinador SST (simulado)', 'Demarcación de la zona de carga.', 'Patio', 'poco');
  perform pg_temp.it(r, 'Cinta de peligro x 500 m', 4, 'Rollo', 48000, null, null, false, 0, 45);
  perform pg_temp.it(r, 'Cono 90 cm reflectivo', 10, 'Unidad', 52000, null, null, false, 0);
  perform pg_temp.h(r, 'solicitada', 'en_compras', 'Sin existencias: pasa a Compras', null, 2);
  perform pg_temp.validar(r, pv1, pv2, null, 12);
  perform pg_temp.h(r, 'por_validar', 'por_emitir_oc', 'Validada', null, 20);
  perform pg_temp.h(r, 'por_emitir_oc', 'por_facturar', 'OC OC-PIL-9012 registrada (SIIGO)', null, 26);
  perform pg_temp.h(r, 'por_facturar', 'por_recibir', 'Factura FE-PIL-9012 registrada', null, 100);
  perform pg_temp.h(r, 'por_recibir', 'por_entregar', 'Recibida conforme a tiempo', null, 170);
  perform pg_temp.est(r, 'por_entregar', format('proveedor_id = %s, oc_numero = %L, oc_fecha = current_date - 8, fecha_compromiso = current_date - 2, factura_numero = %L, factura_fecha = current_date - 5, factura_valor = valor_compra', pv1, 'OC-PIL-9012', 'FE-PIL-9012'));

  -- ===== 8. ENTREGADAS: garantía con reclamo y punto de reorden ==================
  r := pg_temp.req(9013, 'Hidrolavadora industrial para lavado de equipos', 'Mantenimiento', 'Bien', 1, 1, 70, 15, pf, uid,
       'Jefe de taller (simulado)', 'Con garantía de 12 meses: falló y se abrió un reclamo al proveedor.', 'Taller', 'con_tiempo');
  i := pg_temp.it(r, 'Hidrolavadora 3000 psi', 1, 'Unidad', 4300000, 'Motor eléctrico', null, false, 0);
  perform pg_temp.h(r, 'solicitada', 'en_compras', 'Sin existencias: pasa a Compras', null, 4);
  perform pg_temp.validar(r, pv2, pv3, null, 24);
  perform pg_temp.h(r, 'por_validar', 'por_emitir_oc', 'Validada', null, 40);
  perform pg_temp.h(r, 'por_emitir_oc', 'por_facturar', 'OC OC-PIL-9013 registrada (SIIGO)', null, 48);
  perform pg_temp.h(r, 'por_facturar', 'por_recibir', 'Factura FE-PIL-9013 registrada', null, 140);
  perform pg_temp.h(r, 'por_recibir', 'por_entregar', 'Recibida conforme a tiempo', null, 200);
  perform pg_temp.h(r, 'por_recibir', 'por_recibir', '1 garantía registrada', null, 200.1);
  perform pg_temp.h(r, 'por_entregar', 'entregada', 'Solicitante confirmó que recibió', null, 220);
  perform pg_temp.est(r, 'entregada', format('proveedor_id = %s, oc_numero = %L, oc_fecha = current_date - 68, fecha_compromiso = current_date - 62, factura_numero = %L, factura_fecha = current_date - 64, factura_valor = valor_compra, entregada_en = now() - interval %L', pv2, 'OC-PIL-9013', 'FE-PIL-9013', '61 days'));
  insert into public.garantias (requisicion_id, item_id, proveedor_id, descripcion, serial, meses, desde, hasta, condiciones, registrado_por)
  values (r, i, pv2, 'Hidrolavadora 3000 psi', 'HL-30-SIM-001', 12, current_date - 62, (current_date - 62 + interval '12 months')::date, 'No cubre mal uso', uid) returning id into g;
  insert into public.reclamos_garantia (garantia_id, requisicion_id, proveedor_id, falla, fecha_falla, estado, abierto_por, abierto_en, enviado_en, respuesta)
  values (g, r, pv2, 'Pierde presión y bota agua por la bomba a los 10 minutos de uso', current_date - 6, 'enviado', uid, now() - interval '6 days', now() - interval '5 days', 'Simulado: enviado por correo al proveedor con fotos')
  returning id into c;
  perform pg_temp.h(r, 'entregada', 'entregada', 'Reclamo de garantía #' || c || ' abierto: Hidrolavadora 3000 psi', 'Pierde presión y bota agua por la bomba', 24 * 64);
  perform pg_temp.h(r, 'entregada', 'entregada', 'Reclamo de garantía #' || c || ' enviado al proveedor', 'Simulado: correo con fotos', 24 * 65);

  r := pg_temp.req(9014, 'Guantes de nitrilo para lavado de equipos', 'Mantenimiento', 'Bien', 1, 2, 30, 5, pf, uid,
       'Mecánico de turno (simulado)', 'Le duran 30 días: Trazo avisa en Inicio cuándo volver a pedir.', 'Taller', 'agotado');
  perform pg_temp.it(r, 'Guantes de nitrilo calibre 35', 6, 'Par', 14000, null, null, false, 6, 30);
  perform pg_temp.h(r, 'solicitada', 'por_entregar', 'Cubierta 100 % con inventario: no se compra', 'Simulado · Compra evitada: $84.000', 3);
  perform pg_temp.h(r, 'por_entregar', 'entregada', 'Solicitante confirmó que recibió', null, 24);
  perform pg_temp.est(r, 'entregada', 'entregada_en = now() - interval ''29 days''');

  -- ===== DEVUELTA AL SOLICITANTE · RECHAZADA · ANULADA ============================
  r := pg_temp.req(9015, 'Servicio de soldadura para el chasis del tráiler 4', 'Taller Banasan', 'Servicio', 2, 1, 3, 6, pf, uid,
       'Jefe de taller (simulado)', null, 'Tráiler 4', 'poco');
  perform pg_temp.it(r, 'Servicio de soldadura de chasis', 1, 'Servicio', 1800000, null, null, false, 0);
  perform pg_temp.h(r, 'solicitada', 'en_compras', 'Sin existencias: pasa a Compras', 'Es un servicio', 2);
  perform pg_temp.h(r, 'en_compras', 'devuelta_solicitante', 'Devuelta para corrección', 'Simulado: falta indicar el tipo de soldadura y adjuntar fotos del daño', 20);
  perform pg_temp.est(r, 'devuelta_solicitante', 'estado_retorno = ''en_compras''');

  r := pg_temp.req(9016, 'Aire acondicionado para la oficina de patio', 'Administración', 'Bien', 1, 1, 9, 30, pf, uid,
       'Administrador de patio (simulado)', 'Mejora de confort.', 'Oficina patio', 'con_tiempo');
  perform pg_temp.it(r, 'Aire acondicionado minisplit 24.000 BTU', 1, 'Unidad', 3400000, 'Inverter', null, false, 0);
  perform pg_temp.h(r, 'solicitada', 'en_compras', 'Sin existencias: pasa a Compras', null, 3);
  perform pg_temp.validar(r, pv1, pv2, null, 20);
  perform pg_temp.h(r, 'por_validar', 'rechazada', 'Rechazada', 'Simulado: se aplaza al próximo trimestre por presupuesto', 50);
  perform pg_temp.est(r, 'rechazada');

  r := pg_temp.req(9017, 'Tóner para la impresora de almacén', 'Almacén', 'Bien', 1, 1, 5, 10, pf, uid,
       'Auxiliar de almacén (simulado)', null, 'Almacén', 'poco');
  perform pg_temp.it(r, 'Tóner HP 26A', 2, 'Unidad', 320000, null, null, false, 0);
  perform pg_temp.h(r, 'solicitada', 'en_compras', 'Sin existencias: pasa a Compras', null, 2);
  perform pg_temp.h(r, 'en_compras', 'anulada', 'Anulada', 'Simulado: se consiguió en la sede de Barranquilla', 10);
  perform pg_temp.est(r, 'anulada');
end $$;

select numero, estado, prioridad, proyecto, descripcion from public.requisiciones where es_demo order by numero;
