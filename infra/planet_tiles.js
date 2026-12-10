import cf from "cloudfront";

// Rendered by Terraform (templatefile): kvs_id and mosaic_prefixes are filled in at apply time.
const kvs = cf.kvs("${kvs_id}");
const MOSAIC_PREFIXES = ${mosaic_prefixes};
const PATH = /^\/planet-tiles\/([A-Za-z0-9_.-]+)\/gmap\/\d+\/\d+\/\d+\.png$/;

async function handler(event) {
  const request = event.request;
  const match = request.uri.match(PATH);
  if (!match || !MOSAIC_PREFIXES.some((p) => match[1].startsWith(p))) {
    return { statusCode: 404, statusDescription: "Not Found" };
  }

  let key;
  try {
    key = await kvs.get("planet_api_key");
  } catch (e) {
    return { statusCode: 503, statusDescription: "Planet key not configured" };
  }

  request.uri = "/basemaps/v1" + request.uri;
  request.querystring = { api_key: { value: key } };
  return request;
}
