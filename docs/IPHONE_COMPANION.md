# Pair an iPhone with a Mac

1. On your Mac, open **Privacy & connections → Pair iPhone** and unlock your workspace. Under **Shared records**, select what the iPhone can read. You can leave the selection empty to test the connection.
2. Choose **Create pairing link**. If the Mac needs a temporary HTTPS address, Airlock starts one. You can also use an HTTPS domain you control. Keep the Mac awake and Airlock unlocked.
3. Scan the QR with iPhone Camera or privately open the link in Safari. Tap **Connect to Mac** within five minutes and keep that Safari tab open. If the phone shows eight digits, enter them in **Code from your iPhone** on the Mac and choose **Approve iPhone**. The same Safari tab finishes connecting.
4. To test a read, search for a word in a record you selected. Safari displays the filtered text from your Mac. To request a write, create a prepared action under **Privacy & connections → Apps & data** on the Mac and assign it to this iPhone. In Safari, choose **Check actions → Request Mac approval**. You approve or decline the exact action on the Mac.
5. To end access, tap **Disconnect this iPhone** in Safari or revoke the phone on the Mac’s **Pair iPhone** screen.

Keep the one-time link private. On a verified bridge, anyone with the unused link can claim the selected access before it expires. An active connection lasts up to one hour or 100 tool calls. The Mac generates the QR locally. The HTTPS provider handles the phone’s TLS traffic and can see the records you share. Closing the Safari tab discards its session key. The phone can retain information you already copied.

**Verification.** The Mac smoke check decodes the generated QR locally. The iOS Simulator WebKit test pairs through a trusted fixture HTTPS connection, reads an approved fictional memory, checks filtering, requests Mac approval for a fixture action and disconnects. No real mailbox or calendar is touched. The Python tests also exercise revocation, expiry, simultaneous claims, explicit browser origins, Mac workspace lock and relaunch, and denial of other tool endpoints.
