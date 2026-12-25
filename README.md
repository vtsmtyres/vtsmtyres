# VTSM Tyres Business Management System

A mobile-friendly prototype for managing used-tyre inventory and daily business activity.

## Current prototype
- Dashboard overview
- Opening inventory by tyre size, with separate shop and home quantities
- Sales recording with full, part and credit payment options
- Cash and Mobile Money payment selection
- Purchase and expense entry
- Basic reports and activity log
- Owner/staff interface preview

## Important limitations
This is an early front-end prototype. Data is stored in browser local storage on the device and is not shared between users or devices. The owner/staff selector is a preview only, not authentication or secure authorization. Do not use it for live business records or sensitive customer information.

A production release requires a secure backend database, real user authentication, server-enforced permissions, backups, and transaction auditing.

## Database foundation
- `supabase/schema.sql` defines the initial Supabase/PostgreSQL tables, role policies, cost-data separation, and atomic sale entry.
- `SETUP.md` explains how to create the Supabase project, run the schema, create the first owner account, and retrieve the browser connection details.
- The schema does not import the Excel workbook. Opening stock and historical records will be imported only after reconciliation.
- The live sign-in interface and remaining workflows are still under development.

## Publish with GitHub Pages
Repository Settings → Pages → Deploy from a branch → main → /(root).
