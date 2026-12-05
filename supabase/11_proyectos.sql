-- =====================================================================
-- Trazo v2 · 11 · Proyecto de cada requisición
-- El solicitante escribe a qué proyecto va (o de cuál proviene) al pedir.
-- Compras, Almacén, validadores, Facturación o el administrador pueden ponerlo
-- o corregirlo después, y queda en el historial. Se puede correr más de una vez.
-- =====================================================================

alter table public.requisiciones add column if not exists proyecto text;
alter table public.requisiciones drop constraint if exists req_proyecto_ck;
alter table public.requisiciones add constraint req_proyecto_ck check (proyecto is null or length(trim(proyecto)) between 2 and 120);
create index if not exists req_proyecto_idx on public.requisiciones (lower(proyecto));

-- Poner o cambiar el proyecto: roles internos siempre; el solicitante mientras pueda editar su solicitud
create or replace function public.asignar_proyecto(p_req bigint, p_proyecto text)
returns text language plpgsql security definer set search_path = public as $$
declare r public.requisiciones; existente text; nuevo text := nullif(regexp_replace(trim(coalesce(p_proyecto, '')), '\s+', ' ', 'g'), '');
begin
  select * into r from public.requisiciones where id = p_req for update;
  if not found then raise exception 'Requisición no encontrada'; end if;
  if not (public.es_interno() or (r.solicitante_id = auth.uid() and public.req_editable_por_solicitante(p_req))) then
    raise exception 'No puede cambiar el proyecto de esta requisición';
  end if;
  -- si ya existe un proyecto con el mismo nombre (sin importar mayúsculas), se usa ese para no duplicar
  if nuevo is not null then
    select proyecto into existente from public.requisiciones where lower(proyecto) = lower(nuevo) and id <> p_req limit 1;
    nuevo := coalesce(existente, nuevo);
  end if;
  if r.proyecto is not distinct from nuevo then return nuevo; end if;
  update public.requisiciones set proyecto = nuevo where id = p_req;
  insert into public.historial(requisicion_id, de_estado, a_estado, accion, usuario)
  values (p_req, r.estado, r.estado,
          case when nuevo is null then 'Proyecto quitado (era «' || r.proyecto || '»)'
               when r.proyecto is null then 'Proyecto: ' || nuevo
               else 'Proyecto cambiado de «' || r.proyecto || '» a «' || nuevo || '»' end, auth.uid());
  return nuevo;
end $$;
grant execute on function public.asignar_proyecto(bigint, text) to authenticated;

-- Proyectos ya usados, para sugerirlos al escribir (solo nombres y cuántas requisiciones tienen)
create or replace function public.proyectos()
returns table (proyecto text, requisiciones int, abiertas int)
language sql stable security definer set search_path = public as $$
  select min(proyecto), count(*)::int, count(*) filter (where estado not in ('entregada','rechazada','anulada'))::int
  from public.requisiciones where proyecto is not null
  group by lower(proyecto) order by 3 desc, 2 desc, 1 $$;
grant execute on function public.proyectos() to authenticated;

select count(*) filter (where proyecto is not null) as con_proyecto, count(*) as total from public.requisiciones;
