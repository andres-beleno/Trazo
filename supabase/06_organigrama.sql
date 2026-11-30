-- TRAZO v2 · 06 · Organigrama ("quién hace qué") para la app y el asistente
-- Devuelve a las personas con un rol interno (y al administrador). Lo puede consultar cualquier usuario
-- con sesión, para saber a quién le toca cada paso. Se puede ejecutar varias veces.

create or replace function public.organigrama()
returns table (user_id uuid, nombre text, email text, rol public.trazo_rol, nivel_aprobacion smallint, area text)
language sql stable security definer set search_path = public as $$
  select u.user_id, coalesce(nullif(p.nombre, ''), split_part(p.email, '@', 1)), p.email, u.rol, u.nivel_aprobacion, u.area
    from public.usuarios_roles u join public.perfiles p on p.id = u.user_id
   where u.rol <> 'solicitante'
  union
  select p.id, coalesce(nullif(p.nombre, ''), split_part(p.email, '@', 1)), p.email, 'admin'::public.trazo_rol, 3::smallint, null
    from public.perfiles p where p.rol = 'creador'
  order by 4, 5 desc nulls last, 2
$$;
revoke all on function public.organigrama() from public, anon;
grant execute on function public.organigrama() to authenticated;

select rol, count(*) as personas from public.organigrama() group by rol order by rol;
