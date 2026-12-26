"""Resolve direct playback URLs in memory. Never print the API key or full URL."""
import json
from urllib.parse import quote, urlencode, urlsplit
from urllib.request import build_opener, HTTPRedirectHandler, Request


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def movies(server, key_file, selections):
    base = server.rstrip("/")
    parts = urlsplit(base)
    if parts.scheme not in ("http", "https") or not parts.hostname or parts.username or parts.query or parts.fragment:
        raise ValueError("Provide the Emby API root, including /emby if needed")
    key = key_file.read_text().strip()
    if not key:
        raise ValueError("Missing Emby key")
    sources = []
    for i, selection in enumerate(selections, 1):
        title, sep, ext = selection.rpartition("@")
        if not sep or ext not in ("mp4", "mkv", "ts"):
            raise ValueError("Select each original as Movie title@extension")
        query = urlencode(dict(Recursive="true", IncludeItemTypes="Movie", Fields="MediaSources",
                               SearchTerm=title, Limit=100))
        request = Request(base + "/Items?" + query, headers={"X-Emby-Token": key})
        with build_opener(NoRedirect).open(request, timeout=12) as response:
            items = json.load(response)["Items"]
        matches = [(item, s) for item in items if item["Name"].casefold() == title.casefold()
                   for s in item.get("MediaSources", []) if s.get("Container") == ext]
        if len(matches) != 1:
            raise ValueError(f"{title} ({ext}) returned {len(matches)} originals, expected one")
        item, source = matches[0]
        tracks = source.get("MediaStreams", [])
        video = next((t for t in tracks if t["Type"] == "Video"), {})
        audio = next((t for t in tracks if t["Type"] == "Audio"), {})
        profile = f"{ext} {video.get('Width', '?')}w {video.get('Codec', '?')} / {audio.get('Codec', '?')}"
        path = "/Videos/" + quote(str(item["Id"]), safe="") + "/stream." + ext
        query = urlencode(dict(Static="true", MediaSourceId=source["Id"], api_key=key))
        sources.append(dict(id=f"E{i:02}", description=title, kindHint=profile,
                            url=base + path + "?" + query))
    return sources
