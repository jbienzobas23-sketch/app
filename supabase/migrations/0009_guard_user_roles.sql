-- 0009 — Blindar el rol de los usuarios frente a la auto-promoción.
--
-- Problema (detectado 2026-12-11, no lo recogía el análisis A8): la política
-- `users_update` (0003) deja a cualquier usuario con sesión editar SU PROPIA
-- fila de fa_users — la app lo necesita: el alumno elige profesor y paleta, el
-- profesor guarda sus plantillas de instrumento —, pero `app_role()`
-- (0003_rls_helpers) lee el rol de esa misma fila. Un alumno podía hacer PATCH
-- a su perfil con `role: "admin"` y quedar como administrador (leer y escribir
-- todo, incluidas las notas de los demás). Un profesor, igual (staff puede
-- actualizar cualquier fila). Y un profesor también podía BORRAR a los admins
-- (`users_delete` = staff): sin ningún admin, la Edge Function create-user
-- vuelve a aceptar el «bootstrap» anónimo de un admin nuevo.
--
-- Arreglo: un trigger que, para las peticiones hechas con la sesión de un
-- usuario de la app (roles `authenticated`/`anon` de PostgREST) que NO es admin:
--   · UPDATE: impide cambiar `data->>'role'`.
--   · INSERT de una fila NUEVA: solo con rol 'student'. Las altas reales van por
--     create-user con service_role, que no pasa por aquí. Ojo: en un upsert
--     (INSERT … ON CONFLICT DO UPDATE, que es lo que hace el cliente) el
--     trigger BEFORE INSERT se dispara SIEMPRE, también cuando la fila ya
--     existe; en ese caso decide la rama UPDATE.
--   · DELETE: solo filas de alumno.
-- Las Edge Functions (service_role) y las migraciones/consola (postgres) quedan
-- fuera. No toca ninguna política: es una capa más, forward-only.
--
-- Fuera de alcance (anotado): un profesor puede seguir reasignándose alumnos
-- vía `teacherId` y un alumno elegir profesor libremente — la app lo usa así.

create or replace function public.fa_users_guard_role() returns trigger
  language plpgsql
  set search_path = public
as $$
begin
  -- Solo vigila peticiones con la sesión de un usuario de la app.
  if current_user not in ('authenticated', 'anon') then
    return coalesce(new, old);
  end if;
  -- El admin conserva la gestión completa de roles y usuarios.
  if public.app_is_admin() then
    return coalesce(new, old);
  end if;

  if tg_op = 'UPDATE' then
    if (new.data->>'role') is distinct from (old.data->>'role') then
      raise exception 'Solo un administrador puede cambiar el rol de un usuario.'
        using errcode = '42501';
    end if;
    return new;
  elsif tg_op = 'INSERT' then
    if coalesce(new.data->>'role', '') <> 'student'
       and not exists (select 1 from public.fa_users u where u.id = new.id) then
      raise exception 'Solo un administrador puede crear usuarios que no sean alumnos.'
        using errcode = '42501';
    end if;
    return new;
  else -- DELETE
    if coalesce(old.data->>'role', '') <> 'student' then
      raise exception 'Solo un administrador puede borrar profesores o administradores.'
        using errcode = '42501';
    end if;
    return old;
  end if;
end;
$$;

drop trigger if exists fa_users_guard_role on public.fa_users;
create trigger fa_users_guard_role
  before insert or update or delete on public.fa_users
  for each row execute function public.fa_users_guard_role();
