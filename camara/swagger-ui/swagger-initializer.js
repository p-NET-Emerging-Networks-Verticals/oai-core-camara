// Adapted by P-NET (2026) from charts/camara/templates/swagger-ui.yaml of camara-tep (Apache-2.0)
// One Swagger UI listing every CAMARA API's spec, served by the APIs themselves through nginx.conf.
// Auth is off on these APIs, so the chart's Authorize scope filter (files/swagger-scope-filter.js) isn't needed.
window.onload = function () {
  window.ui = SwaggerUIBundle({
    urls: [
      { name: "Device Reachability Status", url: "/device-reachability-status.yaml" },
      { name: "Device Roaming Status", url: "/device-roaming-status.yaml" },
      { name: "Location Verification", url: "/location-verification.yaml" },
      { name: "QoS Profiles", url: "/qos-profiles.yaml" },
      { name: "Quality-On-Demand", url: "/quality-on-demand.yaml" }
    ],
    dom_id: "#swagger-ui",
    deepLinking: true,
    presets: [SwaggerUIBundle.presets.apis, SwaggerUIStandalonePreset],
    plugins: [SwaggerUIBundle.plugins.DownloadUrl],
    layout: "StandaloneLayout",
    operationsSorter: "alpha"
  });
};
