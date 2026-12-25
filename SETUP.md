# VTSM Tyres — database setup

The GitHub Pages site is currently a visual prototype. This repository now includes the first shared-database schema for the production system.

## 1. Create the Supabase project

1. Open https://supabase.com and sign in.
2. Create a new project for VTSM Tyres.
3. Choose a strong database password and keep it private.
4. Wait until the project is ready.

## 2. Install the database schema

1. In the Supabase project, open **SQL Editor**.
2. Choose **New query**.
3. Open `supabase/schema.sql` in this GitHub repository.
4. Copy the full file into the SQL Editor and run it.
5. Confirm that the query completes without errors.

This creates the tables, owner/staff profile structure, row-level security policies and the first atomic sale-recording function. It does not import any of the Excel workbook's business records.

## 3. Create the first user

1. In Supabase, open **Authentication → Users**.
2. Add the owner's email address and set a strong password.
3. In **SQL Editor**, run the following statement, replacing the email with the owner's actual login email:

```sql
update public.profiles p
set role = 'owner',
    full_name = 'Business Owner'
from auth.users u
where p.id = u.id
  and u.email = 'OWNER_EMAIL';
```

New users receive the **staff** role by default. Promote only trusted staff accounts. The owner profile is the only profile allowed to manage staff roles in the application.

## 4. Get the browser connection details

Open **Project Settings → API Keys** (or the project's **Connect** dialog) and copy:
- The project URL.
- The **publishable** key (starts with `sb_publishable_`).

The publishable key is intended for browser applications and is safe to include only when Row Level Security remains enabled and correctly configured. **Never put a secret key, service-role key, or database password in `index.html` or any public GitHub file.**

## Important

- Do not upload the Excel workbook or customer information to this public repository.
- Do not enter live sales until the sign-in screen and database connection have been completed and tested.
- The current owner/staff selector on the prototype is only a preview; it is not authentication.
- Before real use, we still need to complete the sign-in UI, staff account management, purchases and transfer workflows, later payment collection, reversals, reporting, import validation, backups and security testing.
