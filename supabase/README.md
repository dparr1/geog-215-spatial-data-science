# geog215.org sign-in: emailed code or link

Students sign in to https://geog215.org with **their email address**. There
are no passwords. They type their email, and Supabase emails them (through
Resend, from `mail.geog215.org`) a 6-digit code and a link:

- **Code:** they type it into the sign-in screen.
- **Link:** it opens the page they were on with a **Continue** button. The
  button is deliberate. UNC's mail (Microsoft 365 Safe Links) opens every
  link in an email to scan it, so a link that signed you in straight away
  would be used up before the student ever clicked it.

Only emails you've added to the roster (or the instructor list) can sign in.

**Several classes, one database.** Every roster row is an enrollment: a
student in one **course** (e.g. `geog215`) and **term** (e.g. `Fall 2026`).
Each class's site sends its course code (`SDS_COURSE` in
`assets/auth-gate.html`), so a student only gets into the classes they're on
the roster for, and all their progress is filed under that course and term.
The term comes from the student's roster row, never from the browser. The
same email can be in several classes or terms with one account. See
[Adding another class](#adding-another-class).
The database refuses to create an account for any other email. The sign-in
screen shows the same "if this email is on the class list…" message either
way, so it can't be used to find out who is in the class.

Students stay signed in on that browser until they sign out. **Progress:**
the admin page shows four kinds of progress, all recorded for active students
only (never instructors) through `assets/auth-gate.html`:

| What | Table | Recorded when |
| --- | --- | --- |
| Pages opened | `page_progress` | A student opens a page. |
| Chapter quizzes | `chapter_quiz_sessions`, `chapter_quiz_answers` | A student answers a question on a chapter quiz page (see `quizzes/README.md`). Each run through a quiz is a session, with its correct answers, incorrect answers, how many questions were right on the first try, and its score (+100 per right answer plus a 10-point bonus for each right answer in a row before it, -100 per wrong answer; worked out in `record_chapter_quiz_answer`). The second table keeps each student's totals for each question. |
| Weekly quiz leaderboard | (none; reads `chapter_quiz_sessions`) | When a student finishes a quiz, `quiz_week_leaderboard` gives the quiz page the top ten weekly scores in their course and term (weeks run Saturday to Friday, Chapel Hill time; a quiz counts in the week it was started). Students appear under made-up leaderboard names such as "Swift Meridian" (`sds_quiz_nickname`), never their real names, because quiz scores are education records under FERPA. `admin_quiz_week` gives the admin page's **Weekly quizzes** tab every student's scores for a week, with real names and leaderboard names. Section 5d of `setup.sql`. |
| Daily quiz streaks | (none; reads `chapter_quiz_sessions`) | When a student finishes their first quiz of the day, `quiz_day_streak` gives the quiz page how many days in a row (Eastern time) they have finished at least one chapter or unit quiz, and the quiz page shows it with an animated flame and number, Duolingo style. `admin_quiz_day_streaks` adds **Daily streak**, **Longest daily streak** and **Quiz days** columns to the admin page's **Quiz scores** tab. Section 15 of `setup.sql`. |
| Rastie badges | `badge_awards` | `my_badges` works out which badges a student has reached from the tables above (and questions, polls and video viewing) on each page load and soon after a quiz, code run or video, and saves when each was first earned and whether Rastie has shown it to them yet. `admin_badges` gives the admin page's **Badges** tab. Section 21 of `setup.sql`. |
| Daily map puzzle | `puzzle_results` | A student finishes a round of the Daily Map Puzzle (`puzzle.qmd`, `assets/puzzle/puzzle.js`): the day, the round, the right answer, their guesses and whether they solved it. Only the first try at each round counts. The admin page's **Map puzzle** tab shows each student's puzzle days and streak, and the last 14 days. Section 20 of `setup.sql`. |
| Self-check quiz answers | `quiz_responses` | A student picks or types an answer to a webexercises question (`mcq()`, `torf()`, `fitb()`, `longmcq()`). Typed answers are saved when they leave the box or stop typing for 2 seconds. It keeps the latest answer, the number of attempts, and whether they got it right at least once. |
| Code runs | `code_runs` | A student runs a webR cell with **Run Code** or Shift/Ctrl+Enter. Cells that run by themselves when the page loads don't count. It keeps the number of runs, how many ended in an R error, and the code as they last ran it. |
| Quiz wrong answers | `quiz_wrong_answers` | A student gets a chapter or unit quiz question wrong: which wrong answer they picked or typed (multiple choice, true/false, fill in the blank, word tiles; not R code questions), and how many times. Up to 20 different wrong answers per student and question. Used only by the **Stuck points** tab. Section 23 of `setup.sql`. |

Questions and code cells are identified by their text (the question, or the
code a cell starts with), so adding or moving other questions doesn't mix up
their results. Editing a question's wording or a cell's starting code makes it
a new question or cell on the admin page.

| File | What it is |
| --- | --- |
| `supabase/setup.sql` | Tables, the sign-up rules, progress tracking and the admin functions. Run in the SQL Editor. |
| `assets/auth-gate.html` | The sign-in screen on every geog215.org page. |
| `assets/questions.html` | "Ask a question" on highlighted text, and the students' **My questions** list (see [Questions](#questions-on-highlighted-text)). |
| `assets/polls.html` | Poll and survey banner, the poll itself, and the students' **Polls** list (see [Polls and surveys](#polls-and-surveys)). |
| `assets/notifications.html` | The students' **Notifications** button: turns announcements on or off on that device (see [Push notifications](#push-notifications-announcements)). |
| `supabase/functions/push/` | The `push` Edge Function that sends announcements. |
| `assets/tutor.html` | The students' **Ask Rastie** chat (see [Course tutor](#course-tutor)). |
| `supabase/functions/tutor/` | The `tutor` Edge Function: searches the site's pages and asks Claude. `prompt.ts` holds the tutor's rules. |
| `scripts/build-tutor-index.py` | Splits the site's pages into passages and loads them into the tutor's search table (run by `.github/workflows/tutor-index.yml`). |
| `admin/index.html` | Your admin page at https://geog215.org/admin/ (geog215.org only, never daveparr.com). |
| `admin/live.html` | Live polls: write them, present them in class, and see the answers (see [Live polls](#live-polls-in-class)). |
| `live/index.html` | The students' phone page for live polls, at https://geog215.org/live/. |
| `admin/gallery.html` | The class map gallery's settings, approvals and votes (see [Class map gallery](#class-map-gallery-optional)). |
| `gallery.qmd`, `assets/gallery.js`, `assets/gallery.css` | The students' gallery page, at https://geog215.org/gallery.html. `assets/gallery-link.html` shows its sidebar link only while it's on. |

## One-time setup

Do steps 1 to 5 **before** pushing changes to the sign-in screen, because
geog215.org rebuilds on every push and the new screen needs them.

### 1. Resend: send from geog215.org

1. resend.com > **Domains > Add Domain** > `mail.geog215.org`.
2. Add the DNS records Resend lists in Cloudflare (or use Resend's
   Cloudflare auto-configure). These are a DKIM `TXT` record, an SPF `TXT`
   record and an `MX` record. Set each one to **DNS only** (grey cloud).
   Also add a DMARC record (`TXT` at `_dmarc`, value `v=DMARC1; p=none;`),
   which helps delivery to unc.edu.
3. Wait until the domain shows **Verified**.
4. **API Keys > Create API key**, choose *Sending access*, and limit it to
   `mail.geog215.org`. Copy it.

### 2. Supabase: send auth email through Resend

**Authentication > Emails > SMTP Settings** > enable custom SMTP:

| Field | Value |
| --- | --- |
| Sender email | `login@mail.geog215.org` |
| Sender name | `GEOG 215` |
| Host | `smtp.resend.com` |
| Port | `465` |
| Username | `resend` |
| Password | the Resend API key |

Then go to **Authentication > Rate Limits** and raise *emails sent per hour*
(for example to 200). The default is tiny, and a class signing in on the
first day would hit it.

### 3. Supabase: URLs and providers

**Authentication > URL Configuration**

- **Site URL:** `https://geog215.org`
- **Redirect URLs:** add `https://geog215.org/**` (and
  `http://localhost:*/**` if you preview locally).

**Authentication > Sign In / Providers**

- **Email** provider: **enabled**.
- **Allow new users to sign up**: **on**. Each student's account is created
  the first time they ask for a code. `setup.sql` makes the database refuse
  anyone who isn't an active roster student or an instructor.
- **Confirm email**: either setting is fine.
- **Email OTP expiration**: 3600 seconds (1 hour) is a sensible value.

### 4. Supabase: email templates

**Authentication > Emails > Templates.** A student's *first* sign-in uses the
**Confirm signup** template, and every sign-in after that uses **Magic Link**.
Paste this into **both** (subject: `Your GEOG 215 sign-in code`):

```html
<h2>Sign in to the GEOG 215 textbook</h2>
<p>Your sign-in code is:</p>
<p style="font-size:28px;font-weight:bold;letter-spacing:6px">{{ .Token }}</p>
<p>Type it into the sign-in screen, or
  <a href="{{ .RedirectTo }}#token_hash={{ .TokenHash }}&type=email">open the textbook and click Continue</a>.</p>
<p>The code and link work once and expire in an hour. If you didn't ask to
  sign in, you can ignore this email.</p>
```

The link uses `#token_hash=…`, not Supabase's default `{{ .ConfirmationURL }}`.
That way nothing signs in until the student clicks **Continue**, and the token
never reaches Google Analytics or server logs.

### 5. Run the database setup

**SQL Editor** > New query > paste all of `supabase/setup.sql` > **Run**.
It's safe to re-run, and it keeps your students, instructors and progress.
It also:

- adds course and term to the roster and all progress tables, filing
  everything that was there before as `geog215`, `Fall 2026`;
- replaces the old "setup code only" sign-up rule with "roster or instructor
  email";
- links any existing accounts to their roster rows by email;
- removes the password-reset admin function.

Then **Edge Functions** > `redeem-code` > delete it. Nothing uses it any more.

### 6. Set up your admin account

1. Add yourself as an instructor (lowercase email):
   ```sql
   insert into public.instructors (email) values ('you@unc.edu');
   ```
2. Go to https://geog215.org/admin/, enter that email, and sign in with the
   emailed code. Your account is created the first time.

To add another instructor, insert their email the same way.

### 7. Test it yourself

1. On the admin page, add a test student with **an address you can read**,
   for example a personal Gmail address. In a private/incognito window, open
   https://geog215.org, enter it, and sign in once with the code and once
   with the link. Open a page or two; they should appear under **Activity**.
2. Do the same with a **unc.edu** address. Check that the email arrives (not
   in junk or quarantine) and that the link still works after UNC's scanner
   has seen it.
3. Delete the test students afterwards.

## Admin page (https://geog215.org/admin/)

The **Course** and **Term** pickers at the top choose what every tab shows.
The term starts on the course's newest term; pick **All terms** to see
everyone. The page remembers your choice on that browser. You only see the
courses you teach: an instructor whose `courses` is empty (null) sees every
course, and one with `courses = '{geog370}'` sees only GEOG 370.

| Tab | |
| --- | --- |
| **Questions** | Questions students asked about text they highlighted, newest first, with the number still open on the tab. Each shows the student, the page and section (the link opens that spot with the text marked), the highlighted text and the question. **Save answer** shows your answer to the student under *My questions*; **Close without answering** is for ones you dealt with in class or by email; **Reopen**, **Email student** and **Delete** do what they say. The badge says whether the email to you went out. |
| **Students** | Every student with their email, term, group, status (*Has signed in* / *Not signed in yet* / *Locked out*), pages opened, chapter quiz score and success, self-check questions right (of those answered), code runs and last activity. Search by name or email, and filter by group or status. **Lock out** / **Let back in** (this course only), **Delete** (removes them and their progress from this course and term, and their account too unless they're in another course or term). Click a name to see their activity, quiz answers and code runs. |
| **Consent** | Each student's answer on the sign-in consent step: *Agreed*, *Agreed to an older version*, *Chose the PDF* or *No answer yet*, with the version and when, and earlier choices. Change the privacy policy version students must agree to (everyone is asked again). Filter by status or group; **Export to CSV**. See [Course data consent](#course-data-consent). |
| **Polls** | Polls and surveys: write, open and close them, see results, and download responses as CSV or Excel. See [Polls and surveys](#polls-and-surveys). |
| **Class demo** | A shared code that lets anyone read the textbook without an account, for showing it in class. **Turn on** for 1 hour to a week (or until you turn it off), **Turn off now**, set your own code or make a random one, copy the link, and **Show QR code** for the projector. The tab says *On* while it's on. See [Class demo](#class-demo). |
| **Add students** | Paste one student per line as `Name, email` (comma or tab, so two columns pasted from a spreadsheet or Canvas export work too), plus the term (required) and an optional group such as a section. They're added to the course picked in the header. Emails already on that course and term are skipped. Added students can sign in straight away, including students who already have an account from another term or class. |
| **Activity** | The latest page opens, for everyone or one student. |
| **Pages** | How many students have opened each page. |
| **Stuck points** | Where students get stuck, so you know what to reteach. A heat map with a row per chapter (its exercise and quiz pages count toward it) and columns for chapter quiz questions missed the first time, self-checks missed the first time, R code runs that ended in an error, highlight questions and tutor messages, plus a stuck score. Below it, the questions, code boxes and passages that tripped up the most students, with the most common wrong answers and the right one. Click a cell to filter the list. **Export to CSV**. See [Stuck points](#stuck-points). |
| **Quiz scores** | A leaderboard of chapter quiz points: each student's rank, total score, score for each chapter, quizzes finished, best streak and daily quiz streak, highest total first. Filter by group. Click a name to see that student on the Chapter quizzes tab. |
| **Weekly quizzes** | Every student's quiz points for one week (Saturday to Friday), with a column per quiz taken that week, quizzes started and finished, best streak and last quiz. Pick the week (the current week by default) and a group. Shows each student's leaderboard name, the only name other students see on the weekly top-ten leaderboard after a quiz. Export to CSV. GEOG 370's admin page only, for now. |
| **Chapter quizzes** | Results from the quiz page after each chapter, for everyone or one student, and for all chapters or one. **Correct** and **incorrect** count every answer, including re-asks of missed questions, and **success** is correct answers as a share of all answers. *By chapter* gives class totals. *By student* gives each student's quizzes finished, correct and incorrect answers, success, best first-try score, total points for the chapter and best single-quiz score. *Questions* lists every question, hardest first. |
| **Self-checks** | Each self-check question in the chapters, by page: how many students answered it, how many got it right, and total attempts. Pick a student to see their last answer to each question. |
| **Code** | Each webR code cell, by page: how many students ran it, total runs, and how many ended in an error. Pick a student to see the code they last ran in each cell. |
| **Videos** | The YouTube videos embedded in the textbook that students have played on the site: for each, how many students started and finished it (90% or more watched, skipped parts not counted), the average share watched, total time played, a strip showing where in the video students watched, and the most rewatched parts. Pick a video to see every student (including *Not started*), or a student to see every video; filter by group. **Export to CSV** downloads one row per student and video. See [Video viewing](#video-viewing). |
| **Exercise keys** | The answer keys to the chapter exercises (chapters 3 to 19, 21 and 22), for the course picked at the top. **Download** one key, **Download all**, **Upload** or **Replace** a key, or add files with **Upload keys**. See [Exercise answer keys](#exercise-answer-keys). |

Tell students to go to geog215.org and sign in with **the email you added**.
For most, that's their unc.edu address.

While signed in to the admin page you can also read the book (instructors
count as approved), and your own page visits aren't recorded as progress.
Every button calls an `admin_*` function in Supabase that refuses to run
unless you're signed in as an instructor, so the page being public doesn't
let anyone else see or change anything.

**Wrong email on the roster:** if the student hasn't signed in yet, delete
them and add them again with the right email. If they have signed in, do the
same; it also deletes their progress.

## Everyday tasks in SQL

The admin page does most of these. They're here in case you prefer the
**SQL Editor** (or **Table Editor > roster**).

```sql
-- Add students to a course and term (they can sign in with that email straight away)
insert into public.roster (course, term, student_name, email) values
  ('geog215', 'Spring 2027', 'Ada Lovelace', 'ada@unc.edu'),
  ('geog215', 'Spring 2027', 'Grace Hopper', 'grace@unc.edu');

-- Everyone, and whether they've signed in yet
select course, term, student_name, email, user_id is not null as signed_in, active
from public.roster order by course, term, student_name;

-- Lock out of one course (next page load) / let back in
update public.roster set active = false
where course = 'geog215' and term = 'Spring 2027' and email = 'ada@unc.edu';

-- Every page each student has opened
select * from public.instructor_progress order by course, term, student_name, page;
```

Emails must be lowercase. **New term:** add the new students on the admin page
with the new term (for example `Spring 2027`), then lock out last term's:

```sql
update public.roster set active = false where course = 'geog215' and term = 'Fall 2026';
```

**Clearing out an old term** once you've exported what you need (Export to
CSV on the Students tab). This deletes that term's progress and roster rows;
accounts stay, so students in other terms or classes aren't affected:

```sql
delete from public.page_progress         where course = 'geog215' and term = 'Fall 2026';
delete from public.quiz_responses        where course = 'geog215' and term = 'Fall 2026';
delete from public.code_runs             where course = 'geog215' and term = 'Fall 2026';
delete from public.chapter_quiz_answers  where course = 'geog215' and term = 'Fall 2026';
delete from public.chapter_quiz_sessions where course = 'geog215' and term = 'Fall 2026';
delete from public.questions             where course = 'geog215' and term = 'Fall 2026';
delete from public.poll_responses        where course = 'geog215' and term = 'Fall 2026';
delete from public.roster                where course = 'geog215' and term = 'Fall 2026';
```

## Questions on highlighted text

A signed-in student highlights text in a chapter, and an **Ask a question**
button appears under it. They type a question and send it. The site saves it
in `public.questions` (with the highlighted text, page and section) and emails
it to you, one email per question:

- **From** `GEOG 215 Questions <questions@mail.geog215.org>`, **to** the
  course's `questions_email` (GEOG 215: `daveparr@unc.edu`), with the subject
  *New question on* and the page's title.
- It says "A student asked a question" and has the page and section, the
  highlighted text, the question, a link that opens the page with that text
  marked, and a link to the admin page. It deliberately leaves out the
  student's name and email address (UNC's mail filtering held emails that had
  them); the admin page's Questions tab shows who asked.

Answer on the admin page's **Questions** tab. Students see their questions and
your answers under **My questions** in the bottom-right corner of every page
(with a count of new answers). Students only ever see their own questions.

### Setting up the email (once)

1. **Resend > API Keys > Create API key**: name it `geog215 questions`, choose
   *Sending access*, and limit it to `mail.geog215.org`. Copy it.
2. **Supabase > SQL Editor**, with your key in place of `re_...`:
   ```sql
   select vault.create_secret('re_...', 'resend_api_key');
   ```
   This stores it encrypted in Supabase Vault. To replace it later:
   `select vault.update_secret((select id from vault.secrets where name = 'resend_api_key'), 're_new...');`
3. Run `supabase/setup.sql` (it turns on the `pg_net` extension that sends
   the email, and creates the table and functions).
4. Test it: on any chapter page, signed in through /admin/, highlight some
   text and ask a question. It's filed as *Instructor (test)*; check that the
   email arrives and that the Questions tab shows **Emailed**, then delete it.

Without the key, questions are still saved and shown on the admin page; the
Questions tab says *Email not sent: no resend_api_key in Vault*.

To send a course's questions somewhere else (or stop the emails):

```sql
update public.courses set questions_email = 'you@unc.edu' where course = 'geog215';
update public.courses set questions_email = null where course = 'geog215';  -- no emails
```

### Limits

Resend's free plan sends **100 emails a day**, shared with sign-in codes. So:

- Question emails stop after **60 in 24 hours** (all courses together), which
  leaves at least 40 for sign-in codes. Questions past that are still saved
  and appear on the Questions tab (*Email not sent: daily email limit*).
- One student can ask at most **20 questions in 24 hours**.

Both numbers are in `sds_question_email_daily_limit()` and
`sds_question_student_daily_limit()` in `setup.sql`. If the email limit
starts to bite, the emails could become one daily digest instead, or Resend
Pro ($20/month) has no daily cap.

## Polls and surveys

Short polls and longer surveys that students answer on the site. You write
them on the admin page's **Polls** tab; they're stored in `public.polls` and
`public.poll_questions`, and each student's answers in one row of
`public.poll_responses` (section 8 of `setup.sql`).

- **Draft** (where every new poll starts): students never see it.
- **Open**: every signed-in student it's for sees a banner at the top of
  every page until they take it (**Later** hides it until they open a new
  tab). A **Polls** button in the bottom-right corner lists every open poll,
  so they can go back and change their answers.
- **Closed**: hidden again, and answers can't be changed. Every answer is
  kept; **Reopen** brings it back.

A poll is for one term (pick it under **For**) or for every term. Question
types: **Pick one** (radio buttons), **Pick any** (checkboxes), **Scale**
(for example 1 to 5, with labels for the ends), **Short text** and
**Paragraph**. Pick one and Pick any can add an **Other** choice with a text
box. Mark a question **Required** and students can't submit without it.

Poll answers aren't anonymous: they're saved with the student's account,
and the admin page shows names. Students can read only their own.

On the Polls tab:

| Button | |
| --- | --- |
| **New poll** / **Edit** / **Copy** | Write or change a poll. Changing wording after students have answered is fine; removing a question leaves its answers out of the downloads. **Copy** is handy for reusing last term's survey. |
| **Open** / **Close** / **Back to draft** | Show the poll to students, or hide it. |
| **Results** | A summary of each question (counts and shares, the average for scales, every text answer with who wrote it) and a table of responses. Delete a single response there (for example your own test). |
| **CSV** / **Excel** | Download the responses for the term picked in the header: one row per student, one column per question (Pick any answers joined with `;`). The Excel file has a second *Summary* sheet with the counts. Your own test answers are left out unless you tick *Include instructor tests* on the Results view. |
| **Delete** | The poll and every response to it, in every term. Download first. |

**Try a poll yourself:** sign in at /admin/, open the poll, then open any
chapter. You see the banner too (marked *Instructor preview*); your answers
are saved as an instructor test, which the counts and downloads leave out.

`setup.sql` adds an example **Start-of-semester survey** (based on the
Fall 2026 Google Form) as a draft for every term, once. Edit it, open it when
you're ready, or delete it. Re-running `setup.sql` never re-adds or changes it.

A direct link opens a poll on any page: `https://geog215.org/preface.html?sds-poll=<poll id>`
(the id is in `public.polls`), for example from a Canvas announcement.

## Live polls (in class)

Poll Everywhere style questions you show on the classroom screen while
students answer on their phones (section 18 of `setup.sql`).

- **You:** https://geog215.org/admin/live.html (or **Live polls** at the top
  of the admin page). Sign in on the admin page first. Write a poll, press
  **Present**, then **Start poll**.
- **Students:** scan the QR code on the screen, or go to
  **geog215.org/live** and type the 6-character code. The page follows
  along as you move through the questions.

Question types: **Multiple choice** and **Pick several** (tick the right
answer to reveal later), **Scale**, **Word cloud** (1 to 5 words each; click
a word on the screen to hide it), **Open text** (a wall of answers; hover one
to hide it) and **Click on a map** (set the starting view, and optionally
the right place; the screen shows every pin and their mean centre, and once
you reveal the answer, the median miss and each phone's own distance).

Each poll is either **signed in** (the default: only students in the class,
signed in to geog215.org and past the consent step, and answers are saved
with their names, so the **Answers** page shows participation) or
**anonymous** (anyone with the code, no account, no names; the phone keeps a
random id so it gets one answer per question). A poll can't switch once it
has answers.

Presenter controls (keys in brackets): **Prev / Next** (← →), **Voting
open/closed** (V), **Show results** on the screen and phones (R),
**Reveal answer** (A, also closes voting), **QR code** (Q), **Full screen**
(F), hide the control bar (H), **Clear answers**, **End poll**. Results stay
hidden until you show them, so the first answers don't sway the rest.

**Answers** (from the list) shows each question's results, a participation
table (questions answered and right per student) and CSV downloads.

**Why there's a few seconds' delay:** phones ask `live_state()` every 3
seconds and the screen asks `admin_live_results()` every 2. Supabase
Realtime would be instant, but its free plan allows 200 connections and 100
messages a second, which a full 200-student room plus the screen would go
over. Asking costs one small query per phone (about 70 a second with 200
phones), and the answer is tiny when nothing has changed. Pages that aren't
showing (phone locked, tab in the background) stop asking.

Maps use Leaflet with OpenStreetMap's own tiles, which are free for normal
interactive use as long as the attribution shows (it does) and there's no
bulk downloading. They're best effort, with no guarantee. If they're ever
slow or blocked in class, CARTO's basemaps are free for teaching up to 5
million tiles a month with a free key (no account): change `TILES` in both
`live/index.html` and `admin/live.html`.

`setup.sql` adds a draft **Example live poll** with one question of each
type (once; deleting it doesn't bring it back).

## Class map gallery (optional)

Students post maps from their projects to **geog215.org/gallery.html** and
vote for their favorites (section 22 of `setup.sql`). **It is off until you
turn it on.** While it's off, students don't see the **Class Map Gallery**
link in the sidebar (`assets/gallery-link.html` hides it) and the page says
the gallery isn't open. You always see it, so you can try it first.

- **You:** https://geog215.org/admin/gallery.html (or **Map gallery** at the
  top of the admin page). Turn the gallery on or off, open or close posting
  and voting, choose whether students see the vote counts and the top three
  maps for each project ("Class favorites"), and set how many votes each
  student has per project (default 3) and how many maps they can post per
  term (default 4).
- **Approval:** on by default. New maps, and maps whose words a student
  changes, wait for you (**Approve**, **Hide** with an optional note the
  student sees, **Delete**, or **Approve all waiting**).
- **Students:** pick a picture (PNG, JPEG or WebP), a project (1 to 4 or
  Other), a title, alt text (required) and an optional caption, and choose
  whether to **Show my name** ("Ada L."; off by default, so classmates see
  "A classmate"). Only active students who have agreed to the course data
  consent can post, vote or see the gallery, and only maps from their own
  course and term. They can't vote for their own map, and never see who voted.
- **Downloads:** maps with their vote counts, and how many votes each student
  cast (for participation), as CSV.

**Storage on the free plan.** Pictures go in the private Storage bucket
`class-maps` (`<course>/<account id>/`), which `setup.sql` creates (5 MB per
file, images only). Supabase's free plan has 1 GB of file storage, 5 GB of
downloads a month and no image resizing, so the page shrinks each picture in
the student's browser before uploading it: at most 1600 pixels across, plus
a 480-pixel thumbnail for the grid. On the textbook's own map figures that
came to about 100 KB per map (up to about 200 KB), so 200 students posting 4
maps each is roughly 0.1 to 0.2 GB, and a student looking through all 800
thumbnails downloads about 12 MB. The admin page shows
how much is used; when a term is over, download the CSV and use **Delete
every map in this term**. Pictures open through signed links that expire
after a day, so a link copied out of the gallery stops working.

**Removing a student** from the roster deletes their maps and votes in that
course and term; their picture files stay until **Delete unused picture
files** on the gallery admin page.

## Weekly quiz leaderboard

When a student finishes any chapter or unit quiz, the finish card shows
**this week's leaderboard**: the 10 highest quiz point totals in their course
and term, plus their own place if they're further down. Weeks **end on
Friday**: each runs from Saturday 12:00 AM to Friday 11:59 PM Eastern time
(America/New_York). A student's weekly score adds up every quiz session they
started that week (finished or not), with the same points as the Quiz scores
tab. Ties share a place. Locked-out students aren't on it.

Privacy: classmates are shown as "Classmate" unless they tick **Show my first
name and last initial to classmates** under the leaderboard
(`roster.show_on_leaderboard`, per course and term, off by default). A
student's own row says "You". The privacy page says so.

The admin page's **Weekly quiz** tab lists every student's score for a week,
with a week picker (every week with quizzes, plus this week), a group filter
and CSV export. It needs one course and one term picked at the top.

Section 11 of `setup.sql` adds this (`quiz_week_start`, `quiz_week_totals`,
`quiz_week_leaderboard`, `set_leaderboard_name`, `admin_quiz_week`,
`admin_quiz_weeks`). Run it before merging the site changes; until then the
finish card simply shows no leaderboard and the tab says to run it.

## Exercise answer keys

Each chapter from 3 to 19, plus chapters 21 and 22, has an exercise page after the chapter (before
its quiz) with a downloadable `.Rmd` file for students. The files are in
`exercises/` in this repository. Their **answer keys are not**: the repository
and both sites are public, so the keys live in a private Supabase Storage
bucket, `exercise-keys`, which section 10 of `setup.sql` creates. Storage
policies let only an instructor of a course list, download, upload or replace
its keys (they're stored as `<course>/<file>`, for example
`geog215/regression-exercise-key.Rmd`). Students and signed-out visitors
can't see the file names, let alone the files.

To set it up, run `setup.sql` (or just section 10) in the SQL Editor, then
open the **Exercise keys** tab on the admin page, choose **Upload keys** and
pick all the `*-key.Rmd` files at once. A file with the same name as one
already there replaces it, so fixing a key is: edit it, upload it again.

## Class demo

To let a room of students try the textbook before they're on the roster (or
without signing in), open the **Class demo** tab on the admin page, pick how
long to keep it on, and click **Turn on**. Students then either:

- open the link (or scan **Show QR code**), which looks like
  `https://geog215.org/preface.html#demo=TRY-GEOG215`, or
- go to geog215.org, open any textbook page, choose **Have a class demo
  code?** and type the code.

A guest has no Supabase account. On every page load the sign-in gate asks
`demo_access_ok()` (section 12 of `setup.sql`) whether that code is on for the
course right now, so:

- **No emails** are sent, so the demo doesn't use up Resend's 100 emails a
  day, and Supabase's sign-in rate limits don't matter for a whole class on
  one campus network.
- **Nothing a guest does is saved.** Page visits, self-checks, code runs and
  chapter quiz answers aren't recorded, quiz points don't reach the weekly
  leaderboard (guests don't see it either), and *Ask a question*, polls and
  notifications don't appear. Real students' data and the admin tabs are
  untouched. The quizzes, webR code cells and reading settings still work in
  the browser.
- **Turning it off** (or reaching the end time) locks guests out on their
  next page load; they see "The class demo has ended" and the usual email
  sign-in. A student who is signed in with their own email is never affected.
- The tab counts how many people joined (entered the code or opened the
  link) since you last turned it on.

Codes are 6 to 32 letters, digits or dashes; case and spaces don't matter.
**New random code** or **Save code** with a new one stops the old code
working at once. Like the sign-in gate, the code is a front door, not
encryption (the page text is in the downloaded HTML), so a short, easy code
is fine for a class session; turn the demo off afterwards.

To set it up, paste section 12 of `setup.sql` (from `-- 12. Class demo` down
to, not including, `-- Everyday tasks`) into the SQL Editor and run it. It
works for every course: each course has its own code, from the Course picker.

## Video viewing

Every YouTube video embedded in a textbook page (the `{{< video >}}`
shortcode) reports to the database which parts of it each signed-in student
played on geog215.org, through YouTube's IFrame Player API
(`assets/video-tracking.html`, section 13 of `setup.sql`). The **Videos** tab
on the admin page shows it.

- **What's saved:** one row per student and video in `public.video_views`:
  the parts played at least once (as ranges of seconds), their total length
  (*watched*), all playing time including rewatching (*played*), how many
  times each 10-second stretch was played (2 or more = rewatched), whether it
  played to the end, when they first and last played it, and when they
  reached 90% (*finished*). Skipping doesn't count as watching: a student who
  jumps to the end has *Skipped to the end*, not *Finished*.
- **Writes:** the browser saves up what was played and sends it when a video
  starts, about once a minute while it plays, and when it's paused, ends, or
  the page is closed: about a dozen small calls for a 10-minute video. Each
  student has one row per video, so the table stays small (a few hundred
  bytes a row).
- **Limits:** only plays on the site count (not on YouTube itself, and not
  on the public daveparr.com copy or for class demo guests). A video playing
  in a muted or background tab counts as played, so this shows the video
  played, not that anyone watched it. Instructors' plays aren't recorded.
  Like the self-checks, the numbers come from the student's browser, so treat
  them as a record of practice, not a grade.
- **Privacy:** it's on the privacy page and in the consent form (version
  1.4), with YouTube (Google) listed as a service provider. Students who
  signed an earlier version should be asked again.
- **Deleting a student** (admin page, or deleting their roster row) deletes
  their video viewing for that course and term too.

To set it up, paste section 13 of `setup.sql` (from `-- 13. Video viewing`
down to, not including, `-- 14. Course data consent`) into the SQL Editor and run it,
**before** merging the site change. Until then the Videos tab says it isn't
set up and the site's calls are refused quietly.

## Course data consent

The first time a student signs in to a course's site, they see a short
summary of what the site stores, with a link to the privacy page, and pick
**Agree and continue** (after ticking a box) or **No thanks, I'll use the PDF
on Canvas** (`assets/auth-gate.html`, section 14 of `setup.sql`). The
**Consent** tab on the admin page shows each student's choice. This is
consent for running the course site only; research (IRB) consent is a
separate form.

- **What's saved:** one row per choice in `public.course_consents`: the
  student, course, term, privacy policy version, agree or decline, and when.
  Rows are never changed, so earlier choices stay as history.
- **Nothing is recorded before they agree.** Section 14 replaces
  `current_enrollment()`, which every `record_*` function uses, so the
  database refuses page visits, answers, code runs, quiz points, videos,
  questions, poll answers and leaderboard names for a student who hasn't
  agreed to the current version, whatever the browser sends. They can still
  sign in, so the site can ask them. Instructors are never asked.
- **A student who chooses the PDF** stays signed in but the textbook stays
  locked, with a note pointing to the PDF on Canvas and a button to change
  their mind. Only their sign-in account and that choice are kept.
- **Changing the privacy policy:** give `privacy.qmd` a new version number,
  update the short summary (`CONSENT_SUMMARY` in `assets/auth-gate.html`) if
  needed, merge, then type the new version on the Consent tab and click
  **Save and ask everyone again**. Every student is asked again on their next
  page, and nothing is recorded for them until they agree. An empty version
  turns the consent step off for that course.
- **One database, several sites:** `courses.consent_version` is per course.
  Section 14 sets geog215 to 1.5 and geog370 and geog491 to 1.1 (only if they
  have none yet), matching each site's privacy page.
- **Deleting a student** (admin page, or deleting their roster row) deletes
  their consent choices for that course and term too.

To set it up, paste section 14 of `setup.sql` (from `-- 14. Course data
consent` down to, not including, `-- Everyday tasks`) into the SQL Editor and
run it, **then merge the site changes for every course that uses the
database** (GEOG 215, 370 and 491) soon after. From the moment the SQL runs,
nothing is recorded for a student until they have agreed, and a site without
the consent step never asks them. Until the SQL is run, the new sites let
everyone in as before and the Consent tab says it isn't set up.

## Daily quiz streaks

Like Duolingo, the quiz page counts how many days in a row each student has
finished at least one chapter or unit quiz (section 15 of `setup.sql`,
`assets/quiz/quiz.js`). Days run midnight to midnight Eastern time, wherever
the student is. After their **first** quiz of the day, the finish card shows a
flame and the streak number rolling up from yesterday's (4 to 5), the last
seven days as dots, and a short message (extra glow at 7, 14, 30, 50 and 100
days). Later quizzes that day show a small "5-day streak" line instead.

- A streak stays alive through the day after the last quiz day, so a student
  who did a quiz yesterday still sees their streak today until midnight.
- Only finished quizzes count (every question answered correctly).
- Streaks are per course and term, like everything else. Nothing new is
  stored: they're worked out from `chapter_quiz_sessions.completed_at`.
- On daveparr.com, which has no sign-in, the browser keeps the quiz days in
  `localStorage` (`sds-quiz-days`), so readers there get streaks too.
- The admin page's **Quiz scores** tab shows each student's **Daily streak**
  (with a flame when it's still alive), **Longest daily streak** and
  **Quiz days**; hover over a streak for the last quiz day.

To set it up, paste section 15 of `setup.sql` (from `-- 15. Daily quiz
streaks` down to, not including, `-- Everyday tasks`) into the SQL Editor and
run it, then merge the site change. Until the SQL is run, the quiz page shows
no streak and the Quiz scores tab says the section is missing.

## Rastie badges

Students earn badges from Rastie, the textbooks' dragon, for milestones
(section 21 of `setup.sql`, `assets/badges.html`, names and descriptions in
`assets/badges/catalog.js`): 23 badges in seven groups, from **Hatchling**
(first page) and **Chapter One, Done** (first chapter quiz finished) to
**Ten-Day Flame** (10-day quiz streak), **First Map** (code that draws a map
with tmap, `geom_sf`, mapview or leaflet), **Showtime** (a video watched to the
end), **Curious Dragon** (a highlight question) and **Voice Heard** (a poll).

- Badges are worked out from what the site already records
  (`sds_badge_progress`), so nothing new is collected. `badge_awards` keeps
  when each badge was first earned and when the student saw it; a badge stays
  earned even if, say, the code that earned it later errors.
- `my_badges` runs on every page load and a few seconds after a quiz is
  finished, code is run or a video is played. New badges pop up with Rastie
  in the bottom-left corner (one message, even for several at once) and are
  marked seen (`mark_badges_seen`). **Badges** in the bottom-right corner shows
  all of them with progress ("3 of 5 chapters"). Instructors see every badge
  locked.
- Other pages can show the same grid with `window.sdsBadges.render(element)`.
- The admin page's **Badges** tab shows how many students have each badge, each
  student's badges, and a CSV (one column per badge, with the date earned or
  progress).
- To add a badge, add a row to the `values` list in `sds_badge_progress` and an
  entry with the same id to `BADGES` in `assets/badges/catalog.js`. When a
  chapter quiz is added or removed, change `sds_badge_chapter_count()` (21 now).

To set it up, paste section 21 of `setup.sql` (from `-- 21. Rastie badges` to
the end of that section) into the SQL Editor and run it, then merge the site
change. Until then, the Badges button doesn't appear and the Badges tab says
the section is missing.


## Stuck points

The admin page's **Stuck points** tab (section 23 of `setup.sql`) shows which
chapters, quiz questions, code boxes and passages trip students up, so you know
what to reteach. `admin_stuck_points` sums up, for the course and term:

| Kind | From | Tripped up | Still stuck |
| --- | --- | --- | --- |
| Quiz | `chapter_quiz_answers` (unit quiz answers count toward the question's chapter) and `quiz_wrong_answers` | missed it the first time it was asked fresh | answered it but never got it right |
| Self-check | `quiz_responses` | not right on the first try | latest answer is wrong |
| Code | `code_runs` | got an R error at least once | last run was an error |
| Highlight | `questions` (instructor tests left out) | asked about the passage | question still open |
| Tutor | `tutor_messages` (students' messages, by page) | asked the tutor from that page | |

The heat map scales each column against its hottest chapter (rates never
against less than 25%, counts never against less than 3), in five shades, and
the stuck score averages the five columns. Chapter order and the right answers
come from the quiz banks (`quizzes/unit-*.json` and the chapter banks), so they
only show on the course's own site.

`quiz_wrong_answers` is the one new table. `assets/quiz/quiz.js` calls
`record_quiz_wrong_answer` after each wrong answer, with the wrong choice or the
typed text (first 200 characters). Like the other progress tables it is only
written for active students who have agreed to the consent, students can read
only their own rows, and removing a student from a course and term removes
theirs (a trigger on `roster`).

To set it up, paste section 23 of `setup.sql` (from `-- 23. Stuck points` to
the end of the section) into the SQL Editor and run it, then merge the site
change. Until then, the tab says the section is missing and the quiz pages work
as before (the extra call fails quietly). Wrong answers are only saved from
then on; everything else on the tab already has history.

## Push notifications (announcements)

Students who install the site on their home screen (or use a desktop or
Android browser) can tap **Notifications** in the bottom-right corner and
allow notifications. You send announcements, such as "Quiz 3 opens tonight",
from the admin page's **Announcements** tab, one course at a time. Each one
goes to that course's students who are active in the term picked in the
header (or every term), and to your own devices.

Where it works: Chrome, Edge and Firefox on Android, Windows, Mac and Linux,
and Safari on a Mac. On **iPhone and iPad** (iOS 16.4 or later) it works only
from the app on the Home Screen, so in Safari the button explains how to add
it first. Students always have to allow notifications themselves.

How it fits together (section 9 of `setup.sql`):

- `push_subscriptions`: one row per device and course: the student's user
  id, the course code, the device's push address (on Apple's, Google's or
  Mozilla's push service) and its two encryption keys. No message content.
  RLS is on with no policies; `save_push_subscription` and
  `delete_push_subscription` only add or remove the caller's own rows. The
  site saves the row again on every page load while notifications are on.
- `push_announcements`: what you sent and how many devices got it.
- The `push` Edge Function (`supabase/functions/push/`) checks you're an
  instructor of the course (through `admin_push_targets`, with your
  sign-in, so it needs no service-role key), encrypts the message for each
  device, sends it, and removes devices the push service says are gone
  (notifications turned off, or the app deleted). It uses only the Web
  Crypto API, so there are no packages to keep up to date.
- `pwa/sw.js` shows the notification; tapping it opens the page you picked.

Because every row has a course code, GEOG 215 students never get GEOG 370
announcements, and the other way round. A student can have notifications on
for both sites; they're separate apps.

### Setting it up (once, for every course)

1. **Database:** run `setup.sql` again (or just its section 9) in the SQL
   Editor. It only adds the two tables and their functions.
2. **Edge Function:** deploy `supabase/functions/push` as `push` with
   **Verify JWT off** (the function checks who you are through the database):
   ```
   supabase functions deploy push --no-verify-jwt --project-ref liihdtyoqneslfbfgqml
   ```
   Or in the dashboard: **Edge Functions > Deploy a new function > Via
   Editor**, name it `push`, paste `index.ts` and `webpush.ts`, and turn off
   **Enforce JWT verification** in its settings.
3. **Keys (VAPID):** on the admin page's **Announcements** tab, click
   **Make keys**. In the Supabase dashboard, open **Edge Functions >
   Secrets** and add `VAPID_PUBLIC_KEY` and `VAPID_PRIVATE_KEY` with those
   values. Optionally add `VAPID_SUBJECT` = `mailto:` plus your email (push
   services use it to contact the sender if something goes wrong; it
   defaults to https://geog215.org). The private key is a secret: never put
   it in this repo. Make keys only once: new keys stop every existing
   subscription, and students would have to turn notifications on again.
4. **Test:** open the textbook (installed on your phone, or in Chrome on
   your computer), sign in, tap **Notifications** > **Turn on**. Then on the
   Announcements tab use **Send test to my devices**.

### Troubleshooting

- **"Notifications aren't set up for this course yet"** (students): the
  function isn't deployed or has no `VAPID_PUBLIC_KEY`.
- **A student doesn't get them:** check they turned them on (the button
  says **Notifications: on**), that they're active on the roster for the
  term you sent to, and on iPhone that they used the Home Screen app. Phone
  focus modes and notification settings can also hide them.
- **Removed** in the Sent table counts devices that turned notifications off
  or deleted the app; that's normal.

## Course tutor

**Ask Rastie** (bottom-right, on every page after sign-in) is an AI chat
for the course. It answers from this site's own pages, coaches instead of
doing students' work (it asks what they've tried and gives one hint at a
time), shares campus support (CAPS 919-966-3658, 988, 911) when a student
raises a health or safety concern, and refers students to Dr. Parr or a TA,
with their emails and office hours from the Office Hours page, when it isn't
sure or the question is about grades, deadlines, extensions or absences.

How it works:

- **Pages:** `scripts/build-tutor-index.py` turns the chapters, appendices,
  course pages and glossary into about 1,300 short passages (quizzes and
  answer choices are left out) and loads them into `tutor_chunks`. The
  **Tutor index** GitHub Action runs it on every push to `main` that changes
  a page, so the tutor always reads the current site, Office Hours included.
- **A question:** the `tutor` Edge Function checks the student (signed in,
  on the roster, agreed to the privacy policy, tutor on, under the daily
  limit), finds the 6 best-matching passages plus the current page and the
  Office Hours page, and sends them with the chat so far to **Claude Haiku
  5.5** (`claude-haiku-5-5`). Every message and reply is saved in
  `tutor_messages`, flagged `safety`, `referred`, `declined` or `error`.
- **Cost:** about 10,000 input and 700 output tokens per question, about
  $0.0015. 200 students asking 5 questions a week for 15 weeks is about
  $22. The Tutor tab shows an estimate from the actual tokens.
- **The rules** are in `supabase/functions/tutor/prompt.ts`. Change them
  there and redeploy the function.
- **Software documentation:** when the course pages don't answer how a
  tool, function or setting works, Rastie may look it up with Claude's web
  search and web fetch tools, which only reach that course's official
  documentation sites: for 215, r-tmap.github.io, tmap.geocompx.org,
  r-project.org and cran.r-project.org; for 370, docs.qgis.org, qgis.org,
  plugins.qgis.org and pro.arcgis.com; for 491, pro.arcgis.com (the `lookup` list per course in
  `prompt.ts`; an empty list turns it off for that course). At most 2 searches and 2 page reads per question, never for
  course policies. **Cost:** each search is $0.01 (Anthropic's price is $10
  per 1,000), plus about $0.002 for the extra text, so a question that looks
  something up costs about $0.012 to $0.025 instead of $0.0015. If 1 question
  in 10 looks something up, the semester estimate above roughly doubles. The
  Tutor tab's estimate counts tokens only, not the search fees; the Claude
  Console's usage page shows them. Set the Edge Function secret
  `TUTOR_LOOKUP` to `off` to stop all lookups without a redeploy. If
  lookups fail with an error, check that web search and web fetch are
  allowed in the Claude Console's organization settings.

### Setting it up (once)

1. **Database:** run section 16 of `setup.sql` in the SQL Editor.
2. **Claude API key:** at https://platform.claude.com, make an API key (set
   a monthly spend limit on the workspace). In the Supabase dashboard,
   **Edge Functions > Secrets**, add `ANTHROPIC_API_KEY`. Never put it in
   this repo. Optional: `TUTOR_MODEL` to use another model.
3. **Edge Function:** deploy with **Verify JWT off** (the function checks
   the student itself; the new `sb_secret_` keys aren't JWTs):
   ```
   supabase functions deploy tutor --no-verify-jwt --project-ref liihdtyoqneslfbfgqml
   ```
   It saves replies with the project's default secret key, which Supabase
   gives every Edge Function (`SUPABASE_SECRET_KEYS`).
4. **Index key:** in Supabase **Settings > API Keys**, make a secret key
   named `tutor-index`. In GitHub, **Settings > Secrets and variables >
   Actions**, add it as `SUPABASE_SECRET_KEY`. Then run the **Tutor index**
   action once (**Actions > Tutor index > Run workflow**).
5. **Test** while it's off for students: instructors always see **Ask
   Rastie**. When it's right, turn it on in the admin page's **Tutor** tab.

### Admin page: Tutor tab

On/off for students, the daily message limit per student (default 30),
usage and estimated cost, and every conversation with the student's name,
filterable by flag (health or safety, referred, declined, error) and
student, with CSV export and **Delete this term's chats**. Health or safety
conversations have a red edge; check them often.

### Troubleshooting

- **No Ask Rastie button:** it shows for instructors always, and for
  students only when it's on, they're active on the roster and they've
  agreed to the current privacy policy. The button's check is cached for 10
  minutes per browser tab.
- **"The tutor is busy" / errors:** check the function's logs (**Edge
  Functions > tutor > Logs**) and that `ANTHROPIC_API_KEY` is set and the
  Claude account has credit.
- **Answers miss a page:** check the Tutor tab's passage count and "last
  loaded" time; re-run the **Tutor index** action.

## Exercise release (hide exercises until you approve them)

Every exercise page (`/chapters/<name>-exercise.html`) on geog215.org,
geog370.org and geog491.org starts **hidden**. A student (or class demo guest)
who opens a hidden exercise sees the page title and a **Coming soon** note:
the exercise is being tested, and they should check their class Canvas page
for the exercise's data and details. You always see the whole page, with a
red **Hidden from students** (or green **Released**) banner at the top and a
link to the admin page, so you can work through each exercise on the live
site before releasing it.

- **Admin page, Exercises tab**: one row per exercise for the course picked at
  the top, in book order. **Open** opens the page on that course's site;
  **Release** / **Hide** changes what students see on their next page load.
  **Release all** / **Hide all** do every exercise in the course. The tab's
  red number is how many are still hidden.
- **Database** (`setup.sql` section 17): `exercise_releases` (course, page,
  title, book order, released, when and by whom), seeded with the 20
  exercises of each of the three books on Dec 24 2026, all hidden.
  `exercise_status()` is what each exercise page asks; `admin_exercise_releases()`
  and `admin_set_exercise_release()` serve the tab.
- **New exercise**: it's hidden automatically. It appears on the Exercises
  tab the first time you open it on the site while signed in.
- **Site files**: `assets/exercise-release.html` (in each course repo, included
  right after `auth-gate.html`), and one line in each of the gate's three
  unlock paths (signed in, class demo, offline).
- **Before section 17 has been run**, exercise pages show as they always did,
  so merging first doesn't break anything, but nothing is hidden until the SQL
  is in.
- Like the sign-in gate, this hides the page in the browser; it isn't
  encryption. The text is still in the downloaded HTML, the student `.Rmd`
  files under `/exercises/` can still be downloaded by anyone who knows the
  link, and the public daveparr.com copies of the books aren't gated.

## Daily map puzzle

A Wordle-style puzzle at geog215.org/puzzle.html (sidebar: **Daily Map
Puzzle**, under Course; students must be signed in). One puzzle a day, the
same for the whole class, changing at midnight Eastern time, in three rounds:

1. **Place:** name a country (or, every third day, a U.S. state) from its
   outline. Six guesses; each wrong one shows the distance in miles, an arrow
   pointing the way, and how close it is. After three misses it names the
   continent (or Census region).
2. **Projection:** name the projection of a world map from 19 choices. Four
   guesses; each shows whether the guess's family (cylindrical,
   pseudocylindrical, conic, azimuthal) and what it keeps true (shape, area,
   distance, compromise) match. After two misses, Tissot's circles appear.
3. **Map mistake:** a U.S. state map with one design problem (raw counts,
   Mercator, rainbow or diverging colors, equal intervals on skewed data, no
   legend, reversed colors, too many classes, red next to green, missing
   Alaska and Hawaii). Two guesses, then an explanation and a textbook link.

At the end students get a Wordle-style emoji summary to copy, their stats
(puzzle days, rounds solved, streak, guess counts) and how the class did
today (counts only, no names). A **puzzle day** counts for the streak when all
three rounds were played. There's also a practice puzzle (random, not saved),
and `puzzle.html#puzzle=12` plays puzzle #12 as practice, to preview a day
(#1 is December 31, 2026).

- **Database** (section 20): `puzzle_results` (one row per student, day and
  round; first try kept), `record_puzzle_result`, `my_puzzle_stats`,
  `puzzle_class_day`, `admin_puzzle_students`, `admin_puzzle_days`, and a
  roster-delete trigger. Results need the course data consent, like other
  progress; instructors and guests can play but nothing is saved for them.
- **Before section 20 is run**, the puzzle still works, with stats kept in the
  browser only (`localStorage` key `sds-puzzle`), and the Map puzzle tab says
  the section is missing.
- **Content:** the projections and the thematic maps are lists at the top of
  `assets/puzzle/puzzle.js`. The country and state outlines are in
  `assets/puzzle/places.json`, made by `scripts/make-puzzle-data.cjs` from
  Natural Earth (world-atlas and us-atlas); the d3-geo libraries are in
  `assets/puzzle/lib/`.
- Answers are checked in the browser, so treat it as practice, not a grade.

To set it up, paste section 20 of `setup.sql` (from `-- 20. Daily map
puzzle` to the end of that section) into the SQL Editor and run it, then merge
the site change.


## Tokens

Each student's token balance (starting tokens + everything earned − everything
spent), kept on the admin page's **Tokens** tab and shown to each student, for
themselves only, on the site's **My Tokens** page (`my-tokens.qmd`).

- **Database** (`setup.sql` section 24): `token_settings` (per course: starting
  tokens, default 1, and whether students can see their balance, off at first)
  and `token_entries` (one row per change, keyed by roster row, so removing a
  student removes their tokens). `my_tokens()` returns only the caller's own
  balance and history; the `admin_*token*` functions are instructors only.
- **Give or take tokens:** check students in the Balances table, pick a reason
  (presets follow the syllabus: Excellent project +1, University Approved
  Absence +3, late days 5–7 −2, resubmission −2, absence −3, ...) or type one,
  and apply. *Set balance to* makes each checked student's balance that number.
- **Import a spreadsheet:** a CSV, TSV or .xlsx file (Canvas gradebook export,
  Google Sheet downloaded as CSV/.xlsx) or pasted cells. Pick the term at the
  top first. The page guesses the student column (email, name in either
  "Last, First" or "First Last" order, onyen, or anything in the roster's
  Group/note) and the tokens column (a heading with "Token" in it), and whether
  the numbers are balances (set) or changes (add); you can change any of
  them. Every row is previewed with the balance before and after; rows it
  can't match get a student picker. Canvas's "Points Possible" and "Test
  Student" rows are skipped. Each import can be undone from **Recent imports**.
  Old .xls files can't be read; save them as .xlsx or CSV.
- **Turning it on:** run section 24, then on the Tokens tab set *Students can
  see their balance* to *Yes*. Until then My Tokens tells students to check
  Canvas.

## Adding another class

Another class can use this same Supabase project, Resend domain and admin
page. Each class gets its own site (its own copy of the book's Quarto
project, or a different book).

1. **Add the course** (SQL Editor). The code is lowercase letters, numbers
   and dashes:
   ```sql
   insert into public.courses (course, title, site_url)
   values ('geog370', 'GEOG 370: Introduction to GIS', 'https://geog370.org');
   ```
2. **The class's site:** copy `assets/auth-gate.html` and change
   `SDS_COURSE` to the new code (`"geog370"`), plus the title and wording on
   the sign-in card. Include it the same way `_quarto-geog215.yml` does.
3. **Supabase > Authentication > URL Configuration:** add the new site to
   **Redirect URLs** (e.g. `https://geog370.org/**`), or the emailed link
   won't bring students back to it. The code in the email works either way.
4. **Questions email:** set where its questions go:
   `update public.courses set questions_email = 'you@unc.edu' where course = 'geog370';`
   Copy `assets/questions.html` along with the gate.
5. **Email template:** the sign-in email says "GEOG 215". Supabase has one
   template for the whole project, so make its wording general (for example
   "Sign in to your course textbook") once a second class uses it.
6. **Instructors:** you see every course already. To add an instructor for
   only the new class:
   ```sql
   insert into public.instructors (email, courses) values ('ta@unc.edu', '{geog370}');
   ```
   They use the same admin page (https://geog215.org/admin/) and see only
   their courses.
7. **Add students** on the admin page: pick the course in the header, then
   **Add students** with the term.

## Troubleshooting

- **"No email arrived":** check junk/quarantine, and check that the address
  matches the roster exactly. In Resend, **Emails** shows each message and
  whether it was delivered, bounced or blocked. In Supabase, **Logs > Auth**
  shows the request.
- **"That sign-in link has expired":** the link was already used, or it's
  over an hour old. Ask for a new code. Typing the code always works, even
  when the link doesn't.
- **"Too many emails requested":** that's the Supabase rate limit (step 2),
  or Supabase's 60-second wait between codes for the same email.

## Security notes

- The roster, instructor list and everyone's progress can only be read by
  instructors (admin page) or from the dashboard. Students see only their own
  progress rows and can't edit them.
- Self-check and chapter quiz answers are checked in the browser (the answers
  are in the page and in `quizzes/*.json`), so a student who knows how could
  report a wrong answer as right. Treat the Self-checks and Chapter quizzes
  tabs as a record of practice, not a grade.
- Anyone can ask for a code for any email, but only the owner of that inbox
  receives it, and only roster or instructor emails get an account.
- The gate hides pages in the browser but doesn't encrypt them: the page text
  is still in the downloaded HTML, and the same book is public at
  daveparr.com/intro-spatial-data-science/.
- Students who set up with the very first version of the sign-in have
  accounts named `<code>@students.geog215.org`; they show as **No email** on
  the admin page. Delete and re-add them with their real email.

## My Progress page

https://geog215.org/progress.html (**My Progress** in the top menu) shows
each signed-in student, in one place: chapters read, chapter and unit quizzes
finished (best score, tries), total quiz points, daily quiz streak, practice
questions right, and **What's next** (the next tasks from the Semester
Checklist that they haven't ticked; readings tick themselves once read).
Section 19 of `setup.sql` adds it:

- `page_progress.read_at`: the first time a student reached the end of a
  chapter after it had been on screen for a third of its reading time (at
  least 2 minutes). `assets/progress-read.html` decides in the browser and
  calls `record_page_read()`. Chapters opened before this section show as
  *Opened* until the student reads them to the end again.
- `my_progress(p_course, p_student)`: the page's data as one JSON object. A
  student gets only their own. You get one student's when `p_student` is
  their roster code: the **Progress** button on the admin page's Students
  tab opens `progress.html?student=<code>`.

Run section 19 **before** merging the page, or it says the database isn't set up.

Other features can add a card to the page: listen for the `sds:progress`
event on `document` (`detail.data` is the progress, `detail.extras` the
element to add to), or read `window.sdsProgressPage` if your script loads later.
