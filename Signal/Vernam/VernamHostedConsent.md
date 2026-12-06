# Hosted push: consent text

The Vernam app shows this text, unchanged, before it turns on hosted push (SPEC-v0
section 6). The user must tap "I understand, turn on hosted push". The default choice is
"Use my own server". Change this file and the app's copy together.

---

## Turn on hosted push?

To wake your iPhone when a message arrives, a push server must stay logged in to your Signal
account as a linked device. With hosted push, **we run that server for you**.

**What the server operator (us, or anyone who breaks into our server) can do:**

- **Delete your Signal account.**
- **Change your account's recovery key and take your account over.** After a takeover they
  could read new messages that are not protected by a pad, and send messages as you.
- **See when each of your messages arrives and how big it is.** This happens even if nobody
  misuses the server.
- **Know your Signal account id, that you use Vernam, and your iPhone's push token,** and
  keep a record that links them while hosted push is on. A lawful request can reach it.

**What stays safe:**

- **Messages protected by a Vernam pad stay safe, even after a takeover.** The pad is made
  and swapped in person, phone to phone, and is never sent over the network or to the
  server. Your contact's phone holds a copy, so their phone must stay safe too.
- Messages already delivered are not kept on Signal's server, so a takeover does not give
  them to the operator directly. It may if your account has a Signal backup that the
  attacker can restore.

**Everything else does not stay safe** if the server is misused: messages without a pad,
your contacts and groups after a takeover, and the timing of your messages.

**Your other choices:**

- **Use your own server** (or one run by someone you trust). The setup guide is
  `deploy/self-host/README.md` in the Vernam source code.
- **No push.** Messages arrive when you open the app.

You can turn hosted push off at any time in Settings -> Notifications. That deletes your
push registration, and the server stops using your account at your next message. The
server's linked device ("MollySocket") and its password stay until it is removed. If this
iPhone is your primary Signal device, the app removes it. If not, remove "MollySocket" in
Linked devices on your primary device: until then, the operator can still do everything
listed above.

[ Use my own server ]   [ No push ]   [ I understand, turn on hosted push ]
