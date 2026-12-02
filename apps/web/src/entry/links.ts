const component = (encoded: string) => encodeURIComponent(decodeURIComponent(encoded));
const formComponent = (encoded: string) => component(encoded.replaceAll("+", " "));
const formPair = (pair: string) => pair.split("=").map(formComponent).join("=");

export function parseSameOriginRoute(route: string): string | null {
  try {
    const origin = window.location.origin;
    const url = new URL(route, document.baseURI);
    if (origin === "null" || url.origin !== origin) return null;
    const path = url.pathname.split("/").map(component).join("/");
    if (path.startsWith("//")) return null;
    const query = url.search.slice(1).split("&").map(formPair).join("&");
    const fragment = component(url.hash.slice(1));
    return `${path}${query ? `?${query}` : ""}${fragment ? `#${fragment}` : ""}`;
  } catch {
    return null;
  }
}

export function parseConnectLink(link: string): string | null {
  try {
    const url = new URL(link);
    const [parameter, ...others] = url.searchParams;
    if (url.protocol !== "shelfarr:" || url.host !== "connect" || url.pathname || url.hash || !parameter || others.length > 0) return null;
    const [name, server] = parameter;
    const address = new URL(server);
    if (name !== "server" || address.protocol !== "https:" || address.username || address.password || address.search || address.hash) return null;
    return `shelfarr://connect?server=${encodeURIComponent(server)}`;
  } catch {
    return null;
  }
}

function required(parse: (value: string) => string | null, value: string) {
  const parsed = parse(value);
  if (parsed === null) throw new TypeError("Refused an entry link outside its allowed form");
  return parsed;
}

export const sameOriginRoute = (route: string) => required(parseSameOriginRoute, route);
export const connectLink = (link: string) => required(parseConnectLink, link);
