# Changes

The app shows these, so keep each point short and start it with what matters in bold.

## 0.4.0

- **Works with many more big models.** Reading experts from the SSD, on Apple silicon, was made for Qwen4. It now works with other mixture-of-experts models too. In tests with small made-up models of 79 kinds and five real ones, the odds of every word were the same as the usual way.
- **Uses less memory on Apple silicon.** The engine could keep up to 8 GB of closed chats in memory, which could slow the whole Mac down. Now it is 2 GB at most, and nothing when a model only just fits.
- **Reads long messages about three times faster** with Qwen4 35B A3B from the SSD, as the graphics chip now does that part. This needs pictures switched off for the model. Replies can be worded a little differently, but were no worse in tests.
- **Writes a little faster** when experts are read from the SSD: about 13 to 15 tokens a second with Qwen4 on a MacBook Air M4 with 16 GB.
- **Stays quick when the Mac is busy.** Models read from the SSD could slow to almost nothing while other apps were working hard.
- **Asks first when other apps are using the memory a model needs,** as opening it then could slow the whole Mac down.
- **Tries a smaller setup when memory runs out** as a model opens, and says so. For the next day it usually starts with that one.
- **No more crash with unusual models.** Some mixture-of-experts models could stop the engine on Apple silicon at anything but a very short message.
- **Pulling out the drive a model is on** no longer stops the engine while it writes a reply with a model that is read from the drive as it runs. The reply ends with an error instead.

## 0.3.1

- **Localise now tells you about new versions.** It asks GitHub when it opens and once a day, and shows a small box when there is one. You can switch that off in Settings.
- **After an update it says what changed.** What's new is also in Settings, under About.

## 0.3.0

- **Runs models bigger than your Mac's memory.** On Apple silicon, a mixture-of-experts model that does not fit is read from the SSD as it is needed. A MacBook Air M4 with 16 GB writes about 12 to 14 tokens a second with Qwen4 35B A3B, a 35 GB model.
- **No more wrong "too big" warning.** It could show when a model was opened right after the app.

## 0.2.1

- **A model shows its settings before it opens.** Hold Option to skip that once, or switch it off at the bottom of that screen.
