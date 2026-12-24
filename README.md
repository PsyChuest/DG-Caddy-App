# DG Caddy

A disc golf caddy you add to your iPhone Home Screen. Keep a collection of discs and bags, step through course holes, count throws, check live weather, mark tees and baskets with GPS on a satellite map, and ask Jarvis what to throw.

Install: open the site in Safari, tap Share, then Add to Home Screen.

Everything works without an account, with data kept on the phone. With a free account, discs, courses, rounds and settings are saved to it, friends can follow each other's finished rounds, and a round can be shared as a live scorecard. Accounts run on Supabase: `supabase/schema.sql` holds the tables and access rules, and the key in `index.html` is the publishable one. A sign-in page shows before Home and can be skipped. Its Google button appears once the Google provider is on in Supabase (the app address must be the Site URL there). `supabase.js` is supabase-js 2.121.0 (MIT, see `supabase/LICENSE-supabase-js.txt`).

Shared courses: anyone can look up courses other players shared, and signed-in players can add to them. Each player's marks are kept apart, and a hole shows the first map until three players have mapped it, then the median. Stars are averaged, and difficulty starts from votes, then follows real scores. A course's average score sets what rates a 5.0 there, starting at three players and in full from ten. The tables and rules are in `supabase/011_course_library.sql` and `012_average_is_five.sql`; run the files in `supabase/` in number order, and add yourself to `app.admins` to hide or merge courses.

Jarvis's answers use your own Claude API key, added in Profile > Settings.

## License

Copyright (c) 2026 Edgar. All rights reserved. See LICENSE.
