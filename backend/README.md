# Next Stop — Backend (Supabase)

This folder is everything the app needs online: accounts, a real database, photo storage, and the security rules that keep private things private.

```
backend/
  supabase/migrations/20261125000001_core.sql     ← tables, rules, server functions
  supabase/migrations/20261125000002_storage.sql  ← photo bucket
  supabase/seed.sql                               ← 3,049 activities + 12 deals from the app
  app/nsapi.js                                    ← the app's connection code (already inside index.html)
  tests/                                          ← 49 automatic checks of the security rules
```

## What's live once you connect it

| Feature | How it works on the server |
|---|---|
| Sign in | Phone or email 6-digit code. Google/Apple on the website (phone app needs one more step, below). |
| Your progress | Profile, stamps, saved ideas, streaks and plans are saved to your account and follow you to any phone. |
| Events | Real events from real people. Visibility is enforced by the database: anyone / friends (mutual follow) / group members / invited guests only. |
| Group approvals | When a member posts an event in a group, it's **pending** until the leader approves. Members can't approve their own. |
| Private events & creating groups | Need Next Stop+ — checked by the server, so it can't be faked in the app. |
| Deals | Claiming runs on the server: limited quantity, once per person, comfort-level and Plus-only rules. The code is only revealed after a valid claim. |
| Check-ins | Posts (with photos) saved to your account; friends-only by default. |
| Safety | Report and block. Blocking hides that person's posts and events from you. |
| Delete account | "Delete my account" on the You tab. Removes the login, profile, posts, plans and RSVPs (required by Apple and Google). Groups pass to the longest-standing member. |
| Business reports | `deal_stats` shows a business owner how many claims and redemptions each deal got. |

## Set it up (about 20 minutes)

1. **Create the project.** Go to supabase.com, sign up, and click **New project**. Name it `next-stop` and pick the US Central region. Save the database password somewhere safe.
2. **Build the database (on GitHub, nothing to install).**
   - In Supabase click **Connect** (top of the dashboard) → **Session pooler**, copy the connection string, and put your database password in place of `[YOUR-PASSWORD]`. Use the Session pooler one: GitHub can't reach the "Direct connection".
   - In your GitHub repo: **Settings → Secrets and variables → Actions → New repository secret**. Name it `SUPABASE_DB_URL` and paste the string.
   - Go to the **Actions** tab → **Set up database** → **Run workflow**. In about a minute it builds every table, rule and server function and loads all 3,116 activities and the deals. A green check means it worked.
   - Any later change to `backend/supabase/` runs it again automatically. Each change is only applied once (tracked in `ns_migrations`), and the activity list is safe to reload.
3. **Turn on sign-in.** Under **Authentication → Providers**:
   - **Email**: turn on. Then in **Authentication → Email Templates → Magic Link**, add `Your Next Stop code is {{ .Token }}` so people get a 6-digit code.
   - **Phone**: turn on and connect Twilio (Account SID, Auth Token, Messaging Service SID). Texts cost about a penny each.
   - **Google / Apple** (optional, for the website): turn on and paste the IDs from Google Cloud and Apple Developer. Add your GitHub Pages address under **Authentication → URL Configuration → Redirect URLs**.
4. **Connect the app.** Under **Project Settings → API**, copy the **Project URL** and the **anon public** key. Open `index.html`, find `Next Stop backend settings` near the top, and paste them in:
   ```js
   supabaseUrl: "https://YOUR-PROJECT.supabase.co",
   supabaseAnonKey: "eyJhbGciOi..."
   ```
   The anon key is meant to be public. The database rules are what protect the data. **Never** put the `service_role` key in the app.
5. **Give yourself Plus to test.** In **Table Editor → profiles**, set your `plus_until` to a date next year. Users can't change this themselves; later your payment provider will set it.
6. Re-upload `index.html` to GitHub and rebuild the Expo app (`node scripts/build-html.js`).

With the settings blank, the app runs in demo mode exactly like before.

## Adding a business deal
Insert a row in `deals` (title, value, days, qty, min_level, plus_only…) and its code in `deal_codes`. Link it to the business in `businesses` so the owner can see `deal_stats`.

## Next backend steps
- **Payments for Next Stop+**: RevenueCat (App Store/Google Play) or Stripe. Its webhook updates `profiles.plus_until` using the service key in a Supabase Edge Function.
- **Native Apple/Google sign-in in the phone app**: add `expo-apple-authentication` and Google sign-in, then pass the ID token to Supabase (`/auth/v1/token?grant_type=id_token`). Apple requires this for App Store approval if Google sign-in is offered.
- **Push notifications**: Expo push tokens + a scheduled Edge Function for "event tomorrow" reminders.
- **Moderation**: review `reports` in the dashboard. Add an admin role when you have a team.
- **Friends' check-ins in the feed**: the server already stores and protects them. The feed screen needs to show them next to the sample posts.

## Run the security tests yourself
With Postgres installed locally: `PGPORT=5432 sh tests/run.sh`. It sets up the database from scratch and checks 49 rules (for example, "a free user can't host a private event" and "a sold-out deal can't be claimed").
