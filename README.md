# Hannun Calendar

[한국어](README.ko.md)

Hannun Calendar is an open-source calendar board for your Mac desktop. See your schedule, deadlines, projects and notes together. Arrange the calendar and up to four panels on the board’s grid. Press and hold a blank spot on the board to edit the layout, then move or resize the calendar and panels. Use each panel’s title menu to choose what it shows.

Choose Today, Deadlines, Projects, Quick notes, Subscriptions, To-do, Habits, World Clock or Focus Timer. Track your next payment date and estimated monthly average in Subscriptions. Add a habit to track it each day, or add a city to see its local time.

## Download 1.0.0

Hannun Calendar **1.0.0 (build 8)** is the first stable release. The download is for Apple silicon Macs (M series) with macOS 14 Sonoma or later.

[Download for Mac](https://hannun-calendar.vercel.app/#download) · [Install and back up](INSTALL.md)

Using beta.6 or earlier? Install 1.0.0 manually to get the updater. On later betas, choose **Check for Updates…** in the Hannun Calendar menu. You choose whether to install an available update.

Connecting and syncing live calendar accounts and upgrading an existing board with real user data still need verification. Automated checks for calendar and notification behavior used simulated services. Back up your board and important calendar data before upgrading. See the [v1.0.0 release notes](https://github.com/ninejh/hannun-calendar/releases/tag/v1.0.0) for the known trackpad scrolling issue and remaining checks.

## Build from source

Use an Apple silicon Mac with macOS 26.2 or later, Xcode 26.4.1 or later (Swift 6.3.1 or later), and Python 3. Run these commands from this directory.

```sh
zsh scripts/check.sh
zsh scripts/build.sh
```

The build produces an ad hoc signed **Hannun Calendar.app** in the build folder. To try it with sample events, quit any running copy and run the following command.

```sh
open -n 'build/Hannun Calendar.app' --args --demo
```

Demo mode uses sample events, a temporary board and simulated services. [MIT License](LICENSE) · [Sparkle license and notices](Vendor/Sparkle/LICENSE)

## Calendars and privacy

Choose **Connect calendars** to use calendars you’ve already added to macOS. macOS manages sign-in and sync. Give Hannun Calendar full calendar access to read existing events. Saving or moving an event changes the original event.

Notes, projects, subscriptions, layouts and preferences are stored locally in unencrypted files. There is no app account, app server or analytics. Optional weather and exchange-rate requests send rounded city coordinates or currency codes and ordinary connection information. You can turn off these requests in Settings.

Weather icons summarize Open-Meteo data under CC BY 4.0. The free hosted weather service is for noncommercial use. [Open-Meteo](https://open-meteo.com/) · [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) · [Weather service terms](https://open-meteo.com/en/terms)

Frankfurter provides ECB exchange rates. [Frankfurter](https://frankfurter.dev/) · [ECB disclaimer](https://www.ecb.europa.eu/services/using-our-site/disclaimer/html/index.en.html)
