# Where the double tick's time goes

How long a sender waits for ✓✓, step by step, measured on the receiving phone.

## Measure it

1. On the receiving phone: Settings › Help › Tester mode on.
2. Have someone send about 30 messages for each case, waiting for each tick:
   app on screen, app in the background, app closed, phone left alone for an
   hour. Once on Wi-Fi, once on mobile data.
3. Send the log from Settings, then:

```
scripts/tick_times.py vartalap-log.txt
```

It prints the median and the 95th percentile of every step for each case. For
an app Android had to start, that includes loading the Flutter engine and each
part of our own start.
The tick itself is exact: both ends are stamps by the server. Builds up to 108
do not log every step, and their times rest on the phone's own clock.

The server's own hourly line covers everyone, without the steps:
`docker compose -f docker-compose.prod.yml logs app | grep 'Tick times'`.

## A real phone, before (Pixel 10, Firebase, builds 103-107, 16-28 Dec 2026)

30 messages to a closed app, from a tester's ordinary use; network not known.
Times in ms, median / 95th percentile.

| Step | App started for it, nearly all after an idle hour (13) | App's wake already running (17) |
|---|---|---|
| Message to wake: our server, Google, process and engine start | 1,654 / 5,406 | 1,449 / 7,249 |
| Open the chats, fetch, decrypt, store | 1,147 / 2,267 | 281 / 2,743 |
| Make the receipt | 138 / 359 | 117 / 269 |
| Send the receipt | 130 / 1,551 | 114 / 8,891 |
| **Tick** | **2,803 / 7,999** | **3,045 / 10,111** |

- Waiting to be woken is the largest step. How much of it is Google and how
  much is our own start is not in these builds' logs; it is from 109 on.
- The second column includes two waits that are gone since: 9 s per wake (up to
  build 106) and the server's 5 s between wakes (1 s for build 107 and newer,
  server 3.1.2).
- The 8,891 is one receipt whose connection was cut. Its repeat was due after a
  second but went out with the next push. Since 109 the wake waits for it.

## An emulator, after (release build of 109's code, server on the same computer, ntfy)

No distance to the server and a desktop's processor: good for telling the
app's own steps apart, not for how long they take on a phone. Medians, ms.

| Step | App closed (5) | Wake already running (7) | On screen (8) |
|---|---|---|---|
| Message to wake | 1,179 | 270 | |
| of which process start to our code | 301 | 3 | |
| Open the chats | 23 | | |
| Fetch | 9 | 12 | |
| Decrypt and store | 73 | 84 | |
| Make the receipt | 43 | 75 | |
| Send the receipt | 13 | 11 | 6 |
| **Tick** | **1,354** | **449** | **143** |

Where the start goes when the app is closed (8 pushes, 31 Dec 2026, same
emulator): Android starts the process 29, the Flutter engine 64, our own start
until the first request 42, fetch and store 46. A phone's secure storage is a
separate chip and its processor is slower, so its shares will differ.

## The same emulator, without Flutter (1 Jan 2027, release build)

App closed, its process killed before each of 6 messages; medians of the 5 after
the first, ms. "Before" is the same build with Tester mode's Fast delivery off.

| Step | Before | Without Flutter |
|---|---|---|
| Process start to our code | 138 | 47 |
| Open the chats (and read the keys) | 15 | 11 |
| Fetch | 6 | 5 |
| Decrypt and store | 45 | 4 |
| Make the receipt | 26 | 5 |
| Send the receipt | 6 | 10 |
| **The phone's part, added up** | **236** | **82** |

Six messages are few; they show where the time went, not how long a phone takes.

## Still to measure

The four cases on a real phone with build 109, on Wi-Fi and on mobile data, with
Fast delivery on and off. `tick_times.py` lists the two apart.
