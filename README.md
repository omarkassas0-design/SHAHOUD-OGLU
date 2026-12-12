# Shāhöud öğlu — Restaurant Menu & QR Ordering

A bilingual Arabic/English restaurant website and admin dashboard.

## Included
- Arabic is the default language; visitors switch to English manually. The site never follows device language.
- Western digits (`0123456789`) and Syrian pounds (`ل.س`) throughout.
- Responsive menu, category filters, search, product cards and shopping cart.
- Table-specific QR ordering and takeaway orders.
- Orders appear in the admin dashboard; optional WhatsApp handoff.
- Table QR orders accumulate into one open table account until the manager marks it paid.
- Closing a table account records the paid amount and time; the next order starts a new account.
- Admin dashboard: products, categories, tables/QR codes, order statuses, restaurant details and social links.
- Upload product and hero images directly to the Supabase `menu-images` bucket (JPG/PNG/WEBP, max 5 MB).
- Print all active table QR codes from the Tables page.
- No reservations / booking feature.

## 1. Create Supabase project
Create a project at https://supabase.com and keep its Project URL and anon/public key.

## 2. Run the database setup
In Supabase → SQL Editor → New query, paste and run the complete `supabase/schema.sql`.

This creates the tables, public menu read access, a single-admin allowlist, storage bucket and policies, the open table-account system, and the `submit_order` / `close_table_session` database functions. Order totals and item prices are recalculated from the live database; the browser cannot set the stored total.

## 3. Create the one administrator
1. In Supabase → Authentication → Users, choose **Add user** and create the manager account with email and password.
2. Copy that user's UUID.
3. In SQL Editor, run the following, replacing the UUID with the exact Auth user UUID:

```sql
insert into public.app_admins(user_id)
values ('PASTE-AUTH-USER-UUID-HERE');
```

Only this allowlisted account can manage the menu, tables, settings, images and orders. Do not add any other user to `app_admins`.

## 4. Configure the website
Copy `.env.example` to `.env` and fill in:

```env
VITE_SUPABASE_URL=https://YOUR_PROJECT.supabase.co
VITE_SUPABASE_ANON_KEY=YOUR_SUPABASE_ANON_PUBLIC_KEY
```

Use the **anon / publishable** key only. Never put the `service_role` key in frontend code or in `.env` for this Vite app.

## 5. Run locally
Use Node.js LTS (20 or 22 recommended):

```bash
npm install
npm run dev
```

Open the local URL shown by Vite. Admin dashboard: `/admin`.

## 6. Build and deploy
```bash
npm run build
```
Deploy the generated `dist/` folder as a Cloudflare Pages project (Build command: `npm run build`, Output directory: `dist`). Add the same two `VITE_...` environment variables in Cloudflare Pages → Settings → Environment variables, then redeploy.

For QR codes to work after deployment, use the final public domain before printing table codes. If the domain changes later, print fresh QR codes from the dashboard.

## Important launch checks
- Replace the demo dishes and prices from the admin dashboard before opening the site to customers.
- Add restaurant address, opening hours, WhatsApp number (country code, digits only), social links, map URL and hero image.
- Test one table QR order and one takeaway order after deployment.
- Confirm the order arrives in the dashboard and WhatsApp opens if configured.
- Keep the manager password private and enable strong account security in Supabase.
- The frontend uses only the anon/public key; the service-role key must remain secret.

## Current implementation notes
- Image uploads are stored in the public `menu-images` bucket and can be displayed by their public URLs.
- QR print uses the browser print dialog; select “Save as PDF” if you need a PDF file.
- The first setup requires the SQL and administrator allowlist steps above. The project is not connected to your Supabase account until you supply your own project credentials.

## Existing Supabase installation
If you already ran an earlier version of `schema.sql`, run the updated complete `supabase/schema.sql` in SQL Editor. The added table-account section is idempotent and preserves existing orders. New table QR orders will be grouped into an open account; older orders remain in the historical orders list.
