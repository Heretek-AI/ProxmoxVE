/** @type {import('next').NextConfig} */
const nextConfig = {
  // Next 16 builds with Turbopack by default; an explicit (empty) turbopack
  // config silences the "webpack config and no turbopack config" error.
  // The webpack fn below is inert under Turbopack (kept for webpack runs).
  turbopack: {},
  webpack: (config) => {
    config.resolve.alias.canvas = false;

    return config;
  },
  images: {
    remotePatterns: [
      {
        protocol: "https",
        hostname: "**",
      },
    ],
  },

  env: {
    BASE_PATH: "ProxmoxVE",
  },

  eslint: {
    ignoreDuringBuilds: true,
  },

  output: "export",
  // GitHub Pages cannot serve /scripts when both scripts.html and a scripts/ directory
  // exist, so every page is exported as <route>/index.html.
  trailingSlash: true,
  basePath: `/ProxmoxVE`,
};

export default nextConfig;
