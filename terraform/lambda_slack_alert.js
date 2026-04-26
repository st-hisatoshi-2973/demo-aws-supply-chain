const https = require("https");

exports.handler = async (event) => {
  const detail = event.detail || {};

  const message = {
    text: [
      "🚨 *AWS leaked key demo alert*",
      "",
      `*User:* ${detail.userIdentity?.userName || "unknown"}`,
      `*Event:* ${detail.eventName || "unknown"}`,
      `*Source IP:* ${detail.sourceIPAddress || "unknown"}`,
      `*Region:* ${detail.awsRegion || "unknown"}`,
      `*Time:* ${detail.eventTime || "unknown"}`,
      `*UserAgent:* ${detail.userAgent || "unknown"}`
    ].join("\n")
  };

  if (!process.env.SLACK_WEBHOOK_URL) return { statusCode: 200, body: "skipped" };
  await postToSlack(process.env.SLACK_WEBHOOK_URL, message);

  return {
    statusCode: 200,
    body: "ok"
  };
};

function postToSlack(webhookUrl, payload) {
  return new Promise((resolve, reject) => {
    const body = JSON.stringify(payload);
    const url = new URL(webhookUrl);

    const req = https.request(
      {
        hostname: url.hostname,
        path: url.pathname + url.search,
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "Content-Length": Buffer.byteLength(body)
        }
      },
      (res) => {
        res.on("data", () => {});
        res.on("end", resolve);
      }
    );

    req.on("error", reject);
    req.write(body);
    req.end();
  });
}