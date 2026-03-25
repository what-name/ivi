/**
 * ivi Spotify tool — search catalog + play specific content.
 *
 * Search routes through ivi-proxy (holds Spotify Client Credentials).
 * Play uses AppleScript to tell Spotify to play a URI directly.
 *
 * No user OAuth needed. Zero setup for the user.
 */

import { Type } from "@sinclair/typebox";
import type { ToolDefinition } from "@mariozechner/pi-coding-agent";

const SpotifyParams = Type.Object({
  action: Type.Union([Type.Literal("search"), Type.Literal("play")], {
    description: "search: find tracks/albums/artists/playlists. play: play a Spotify URI.",
  }),
  query: Type.Optional(
    Type.String({ description: "Search query (for action=search). Natural language, e.g. 'Yeezus Kanye West'" })
  ),
  type: Type.Optional(
    Type.String({ description: "Search type (for action=search): track, album, artist, playlist. Default: track" })
  ),
  uri: Type.Optional(
    Type.String({ description: "Spotify URI to play (for action=play), e.g. spotify:track:xxx or spotify:album:xxx" })
  ),
});

export const spotifyTool: ToolDefinition<typeof SpotifyParams> = {
  name: "spotify",
  label: "Spotify",
  description:
    "Search the Spotify catalog and play music. Search finds tracks, albums, artists, or playlists. Play starts a specific Spotify URI. Works only with Spotify app.",
  promptSnippet: `spotify: Search Spotify catalog and play music.

Search for music:
  spotify({action: "search", query: "Yeezus Kanye West", type: "album"}) → album results with URIs
  spotify({action: "search", query: "Black Skinhead"}) → track results (default type: track)
  spotify({action: "search", query: "Dolly Parton", type: "artist"}) → artist results

Play a specific URI (from search results):
  spotify({action: "play", uri: "spotify:track:722tgOgdIbNe3BEyLnejw4"}) → plays in Spotify

Typical flow for "play [song]":
  1. Search for the song/album/artist
  2. Pick the best match from results
  3. Play the URI

For generic media controls (pause, skip, seek, now-playing) use the system tool's media commands instead — those work with any app, not just Spotify.`,
  parameters: SpotifyParams,
  async execute(_toolCallId, params, _signal, _onUpdate, _ctx) {
    if (params.action === "search") {
      return handleSearch(params.query, params.type);
    } else if (params.action === "play") {
      return handlePlay(params.uri);
    }
    return {
      content: [{ type: "text" as const, text: `Unknown action: ${params.action}` }],
      details: undefined,
    };
  },
};

async function handleSearch(query?: string, type?: string) {
  if (!query) {
    return {
      content: [{ type: "text" as const, text: "Error: 'query' is required for search." }],
      details: undefined,
    };
  }

  const searchType = type || "track";
  console.log(`[spotify] Searching: "${query}" (type: ${searchType})`);
  const startTime = Date.now();

  const proxyUrl = process.env.IVI_PROXY_URL || "https://ivi-proxy.example.workers.dev";

  const res = await fetch(`${proxyUrl}/v1/spotify/search`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "Authorization": `Bearer ${process.env.IVI_PROXY_SECRET || ""}`,
    },
    body: JSON.stringify({ q: query, type: searchType, limit: 5 }),
  });

  if (!res.ok) {
    const text = await res.text();
    console.error(`[spotify] Search failed: ${res.status} ${text}`);
    return {
      content: [{ type: "text" as const, text: `Spotify search failed (${res.status}): ${text}` }],
      details: undefined,
    };
  }

  const data = (await res.json()) as { results: any[] };
  const elapsed = Date.now() - startTime;
  console.log(`[spotify] ${data.results.length} results in ${elapsed}ms`);

  if (data.results.length === 0) {
    return {
      content: [{ type: "text" as const, text: "No results found on Spotify." }],
      details: undefined,
    };
  }

  // Format results compactly for the LLM
  const lines = data.results.map((r: any, i: number) => {
    const parts = [`${i + 1}. "${r.name}"`];
    if (r.artist) parts.push(`by ${r.artist}`);
    if (r.album) parts.push(`(${r.album})`);
    if (r.duration) {
      const m = Math.floor(r.duration / 60);
      const s = r.duration % 60;
      parts.push(`[${m}:${String(s).padStart(2, "0")}]`);
    }
    parts.push(`\n   URI: ${r.uri}`);
    return parts.join(" ");
  });

  return {
    content: [{ type: "text" as const, text: lines.join("\n") }],
    details: undefined,
  };
}

async function handlePlay(uri?: string) {
  if (!uri) {
    return {
      content: [{ type: "text" as const, text: "Error: 'uri' is required for play." }],
      details: undefined,
    };
  }

  console.log(`[spotify] Playing: ${uri}`);

  try {
    const proc = Bun.spawn([
      "osascript",
      "-e",
      `tell application "Spotify" to play track "${uri}"`,
    ], { stdout: "pipe", stderr: "pipe" });

    const [stdout, stderr] = await Promise.all([
      new Response(proc.stdout).text(),
      new Response(proc.stderr).text(),
    ]);
    const exitCode = await proc.exited;

    if (exitCode !== 0) {
      const err = stderr.trim() || stdout.trim();
      console.error(`[spotify] Play failed: ${err}`);
      return {
        content: [{ type: "text" as const, text: `Failed to play: ${err}` }],
        details: undefined,
      };
    }

    return {
      content: [{ type: "text" as const, text: `Playing ${uri}` }],
      details: undefined,
    };
  } catch (err: any) {
    console.error(`[spotify] Play error: ${err.message}`);
    return {
      content: [{ type: "text" as const, text: `Error: ${err.message}` }],
      details: undefined,
    };
  }
}
