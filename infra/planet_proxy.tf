# Planet basemap tiles for the web app, fetched through CloudFront so the Planet API key never
# reaches the browser:
#   https://<cloudfront>/planet-tiles/<mosaic>/gmap/{z}/{x}/{y}.png
#     -> https://tiles.planet.com/basemaps/v1/planet-tiles/<mosaic>/gmap/{z}/{x}/{y}.png?api_key=<key>
# The key lives in a CloudFront KeyValueStore; set it with scripts/set_planet_key.sh.
# Only mosaic names starting with one of planet_mosaic_prefixes are proxied, so the endpoint
# can't be used to reach the rest of the Planet API with this key.

resource "aws_cloudfront_key_value_store" "planet" {
  name    = "${var.name}-planet"
  comment = "Planet API key for the basemap tile proxy"
}

locals {
  planet_kvs_id = element(split("/", aws_cloudfront_key_value_store.planet.arn), 1)
}

resource "aws_cloudfront_function" "planet_tiles" {
  name                         = "${var.name}-planet-tiles"
  runtime                      = "cloudfront-js-2.0"
  comment                      = "Add the Planet API key to basemap tile requests"
  publish                      = true
  key_value_store_associations = [aws_cloudfront_key_value_store.planet.arn]
  code = templatefile("${path.module}/planet_tiles.js", {
    kvs_id          = local.planet_kvs_id
    mosaic_prefixes = jsonencode(var.planet_mosaic_prefixes)
  })
}

resource "aws_cloudfront_origin_request_policy" "planet_tiles" {
  name    = "${var.name}-planet-tiles"
  comment = "Forward only the query string (with the injected api_key) to Planet"
  cookies_config {
    cookie_behavior = "none"
  }
  headers_config {
    header_behavior = "none"
  }
  query_strings_config {
    query_string_behavior = "all"
  }
}
