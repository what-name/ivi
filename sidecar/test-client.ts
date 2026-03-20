const ws = new WebSocket("ws://localhost:52945");
ws.onopen = () => {
  console.log("Connected!");
  ws.send(JSON.stringify({ type: "message", content: "say hi in 5 words" }));
};
ws.onmessage = (e) => {
  const msg = JSON.parse(e.data as string);
  if (msg.type === "text") process.stdout.write(msg.content);
  if (msg.type === "done") { console.log("\n[DONE]"); process.exit(0); }
  if (msg.type === "error") { console.log("\n[ERROR]", msg.content); process.exit(1); }
};
setTimeout(() => { console.log("\n[TIMEOUT]"); process.exit(1); }, 30000);
