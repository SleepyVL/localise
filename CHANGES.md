# Changes

The app shows these, so keep each point short and start it with what matters in bold.

## 0.4.0

- **Works with many more big models.** Reading experts from the SSD was made for Qwen4. It now handles 79 kinds of mixture-of-experts model, and gives the same answers as running them the usual way.
- **Uses less memory on Apple silicon.** The engine could keep up to 8 GB of closed chats in memory, which could slow the whole Mac down. Localise now sets a limit that fits your Mac.
- **Asks first when other apps are using the memory a model needs,** as opening it then could slow the whole Mac down.
- **Tries a smaller setup when memory runs out,** says so, and starts with that one next time.
- **No more crash with unusual models.** Some mixture-of-experts models could stop the engine on Apple silicon when a message was long.
- **Pulling out the drive a model is on** now ends the reply with an error, when the model is being read from it as it runs.

## 0.3.1

- **Localise now tells you about new versions.** It asks GitHub when it opens and once a day, and shows a small box when there is one. You can switch that off in Settings.
- **After an update it says what changed.** What's new is also in Settings, under About.

## 0.3.0

- **Runs models bigger than your Mac's memory.** On Apple silicon, a mixture-of-experts model that does not fit is read from the SSD as it is needed. A MacBook Air M4 with 16 GB writes about 12 to 14 tokens a second with Qwen4 35B A3B, a 35 GB model.
- **No more wrong "too big" warning.** It could show when a model was opened right after the app.

## 0.2.1

- **A model shows its settings before it opens.** Hold Option to skip that once, or switch it off at the bottom of that screen.
