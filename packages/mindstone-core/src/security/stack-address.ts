import { lookup as dnsLookup, type LookupAddress } from "node:dns";
import { existsSync, readFileSync } from "node:fs";
import { request as httpRequest, type IncomingHttpHeaders, type RequestOptions } from "node:http";
import { isIP } from "node:net";
import { networkInterfaces } from "node:os";
import { Readable } from "node:stream";

/**
 * Stack services the gateway reaches by name (the sandbox; the deck service): their addresses come
 * from the gateway's environment (MINDSTONE_SANDBOX_URL, MINDSTONE_DECKS_MCP_URL), plain http on the
 * stack's own networks. The gateway only connects to such a service on a network it is directly
 * attached to: every address the name resolves to must be inside one of the gateway's own
 * interfaces' subnets (loopback included, for a gateway and service on one machine), or the call is
 * refused. The checked address is the one connected to: the name is not looked up again between the
 * check and the connection.
 */

export type StackAddressResolver = (hostname: string) => Promise<Array<{ address: string; family: number }>>;
export type StackInterface = { address: string; netmask: string; family: string | number; cidr?: string | null; name?: string; internal?: boolean };
export type StackInterfaces = () => StackInterface[];

/** Where the gateway's addresses may be: which interfaces carry its default route, and whether it runs in a container. */
export type StackSurroundings = {
  /** Interfaces that carry a default route: the gateway's way out, shared with the stack's other services. */
  defaultRouteInterfaces: string[];
  /** In a container, loopback is the gateway's own container, never a stack service. */
  inContainer: boolean;
};

export type StackAddressOptions = {
  /** What the address is for, in messages: "sandbox", "deck service". */
  label: string;
  /** Tests: a stand-in for the system resolver. */
  resolve?: StackAddressResolver;
  /** Tests: a stand-in for the machine's interfaces. */
  interfaces?: StackInterfaces;
  /** Tests: a stand-in for the default routes and the container marker. */
  surroundings?: () => StackSurroundings;
  /** Where a refusal is written. One line, no secrets. Defaults to stderr. */
  log?: (line: string) => void;
};

export class StackAddressError extends Error {
  readonly code = "stack_address";
  override name = "StackAddressError";
}

const systemResolve: StackAddressResolver = (hostname) =>
  new Promise((resolve, reject) => {
    dnsLookup(hostname, { all: true, verbatim: true }, (error, addresses) => {
      if (error) reject(error);
      else resolve((addresses as LookupAddress[]).map((entry) => ({ address: entry.address, family: entry.family })));
    });
  });

const systemInterfaces: StackInterfaces = () =>
  Object.entries(networkInterfaces()).flatMap(([name, entries]) => (entries ?? []).map((entry) => ({ address: entry.address, netmask: entry.netmask, family: entry.family, cidr: entry.cidr, name, internal: entry.internal })));

/** Default routes from Linux's tables (/proc/net/route, /proc/net/ipv6_route); none elsewhere. */
export function systemSurroundings(read: (path: string) => string = (path) => readFileSync(path, "utf8"), exists: (path: string) => boolean = existsSync): StackSurroundings {
  const names = new Set<string>();
  try {
    for (const line of read("/proc/net/route").split("\n").slice(1)) {
      const [iface, destination, , , , , , mask] = line.trim().split(/\s+/);
      if (iface && destination === "00000000" && mask === "00000000") names.add(iface);
    }
  } catch { /* not Linux */ }
  try {
    for (const line of read("/proc/net/ipv6_route").split("\n")) {
      const fields = line.trim().split(/\s+/);
      if (fields.length >= 10 && /^0{32}$/.test(fields[0]) && fields[1] === "00" && fields[9] !== "lo") names.add(fields[9]);
    }
  } catch { /* not Linux, or no IPv6 */ }
  return { defaultRouteInterfaces: [...names], inContainer: exists("/.dockerenv") };
}

/** An address as a number, with its bit length; undefined when it isn't an IP address. */
function toBits(address: string): { value: bigint; bits: number } | undefined {
  const plain = address.replace(/^\[|\]$/g, "").replace(/%.*$/, "");
  const kind = isIP(plain);
  if (kind === 4) {
    const parts = plain.split(".").map(Number);
    return { value: parts.reduce((sum, part) => (sum << 8n) + BigInt(part), 0n), bits: 32 };
  }
  if (kind === 6) {
    let [head, tail] = plain.includes("::") ? plain.split("::") : [plain, undefined];
    const headParts = head ? head.split(":") : [];
    let tailParts = tail !== undefined && tail !== "" ? tail.split(":") : [];
    // A trailing dotted IPv4 part counts as two groups.
    const expand = (parts: string[]) => parts.flatMap((part) => {
      if (!part.includes(".")) return [part];
      const v4 = part.split(".").map(Number);
      return [((v4[0] << 8) | v4[1]).toString(16), ((v4[2] << 8) | v4[3]).toString(16)];
    });
    const headGroups = expand(headParts);
    tailParts = expand(tailParts);
    const missing = 8 - headGroups.length - tailParts.length;
    const groups = tail === undefined ? headGroups : [...headGroups, ...Array(Math.max(0, missing)).fill("0"), ...tailParts];
    if (groups.length !== 8) return undefined;
    const value = groups.reduce((sum, group) => (sum << 16n) + BigInt(parseInt(group || "0", 16)), 0n);
    // An IPv4-mapped address (::ffff:a.b.c.d, in any spelling) is compared as IPv4: that is how the
    // kernel routes it.
    if (value >> 32n === 0xffffn) return { value: value & 0xffffffffn, bits: 32 };
    return { value, bits: 128 };
  }
  return undefined;
}

function prefixOf(netmask: string, cidr: string | null | undefined): number | undefined {
  const fromCidr = cidr ? Number(cidr.split("/")[1]) : NaN;
  if (Number.isInteger(fromCidr)) return fromCidr;
  const mask = toBits(netmask);
  if (!mask) return undefined;
  let count = 0;
  for (let bit = mask.bits - 1; bit >= 0; bit -= 1) {
    if ((mask.value >> BigInt(bit)) & 1n) count += 1;
    else break;
  }
  return count;
}

/**
 * True when the address can be a stack service on one of the gateway's own networks:
 * - inside the subnet of one of the gateway's interfaces;
 * - not on an interface that carries the gateway's default route (its way out, which the stack's
 *   other services and the host share): the stack's services sit on networks of their own;
 * - not the gateway's own address, nor the subnet's network, broadcast or gateway (first) address,
 *   which on a container network is the host;
 * - loopback only outside a container (a native gateway with a service on the same machine).
 */
export function addressOnAttachedNetwork(address: string, interfaces: StackInterface[], surroundings: StackSurroundings = { defaultRouteInterfaces: [], inContainer: false }): boolean {
  const target = toBits(address);
  if (!target) return false;
  return interfaces.some((entry) => {
    const own = toBits(entry.address);
    const prefix = prefixOf(entry.netmask, entry.cidr);
    if (!own || own.bits !== target.bits || prefix === undefined || prefix < 0 || prefix > own.bits) return false;
    // A /0 would be "everything": no real interface has one, and it would make the check empty.
    if (prefix === 0) return false;
    const shift = BigInt(own.bits - prefix);
    if (own.value >> shift !== target.value >> shift) return false;
    const loopback = entry.internal === true || (own.bits === 32 ? own.value >> 24n === 127n : own.value === 1n);
    if (loopback) return !surroundings.inContainer;
    if (entry.name && surroundings.defaultRouteInterfaces.includes(entry.name)) return false;
    if (target.value === own.value) return false;
    const network = (own.value >> shift) << shift;
    const size = 1n << shift;
    if (size >= 4n && (target.value === network || target.value === network + 1n || (own.bits === 32 && target.value === network + size - 1n))) return false;
    return true;
  });
}

/**
 * Resolves a stack service's host and returns the addresses to connect to (IPv4 first: the stack's
 * services listen on IPv4), or throws StackAddressError. Every address the name resolves to must be
 * on an attached network: a mixed answer is refused, not narrowed to its good half.
 */
export async function checkStackAddress(hostname: string, options: StackAddressOptions): Promise<{ address: string; family: number; addresses: Array<{ address: string; family: number }> }> {
  const interfaces = (options.interfaces ?? systemInterfaces)();
  const surroundings = (options.surroundings ?? (() => systemSurroundings()))();
  const host = hostname.replace(/^\[|\]$/g, "");
  let addresses: Array<{ address: string; family: number }>;
  if (isIP(host)) addresses = [{ address: host, family: isIP(host) }];
  else {
    try {
      addresses = await (options.resolve ?? systemResolve)(host);
    } catch (error) {
      throw new StackAddressError(`the ${options.label} address doesn't resolve (${(error as NodeJS.ErrnoException)?.code ?? "error"}): the service may be stopped`);
    }
  }
  if (addresses.length === 0) throw new StackAddressError(`the ${options.label} address doesn't resolve: the service may be stopped`);
  const off = addresses.filter((entry) => !addressOnAttachedNetwork(entry.address, interfaces, surroundings));
  if (off.length > 0) {
    const message = `the ${options.label} address resolves off the stack network: refusing`;
    (options.log ?? ((line: string) => process.stderr.write(`${line}\n`)))(`[mindstone] ${message} (${host} -> ${off.map((entry) => entry.address).join(", ")})`);
    throw new StackAddressError(message);
  }
  const ordered = [...addresses.filter((entry) => entry.family === 4), ...addresses.filter((entry) => entry.family !== 4)];
  return { ...ordered[0], addresses: ordered };
}

/** Rejects as soon as the signal stops, whatever the promise is still doing (a name lookup can't be cancelled). */
function untilStopped<T>(promise: Promise<T>, signal: AbortSignal | undefined): Promise<T> {
  if (!signal) return promise;
  return new Promise<T>((resolve, reject) => {
    const stop = () => reject(signal.reason ?? new DOMException("aborted", "AbortError"));
    if (signal.aborted) return stop();
    signal.addEventListener("abort", stop, { once: true });
    promise.then(
      (value) => { signal.removeEventListener("abort", stop); resolve(value); },
      (error) => { signal.removeEventListener("abort", stop); reject(error); },
    );
  });
}

function toHeaders(raw: IncomingHttpHeaders): Headers {
  const headers = new Headers();
  for (const [key, value] of Object.entries(raw)) {
    if (value === undefined) continue;
    for (const one of Array.isArray(value) ? value : [value]) headers.append(key, one);
  }
  return headers;
}

/**
 * A fetch for one stack service: plain http only, the host checked with checkStackAddress on every
 * request, and the connection made to the checked address (Node's own lookup is replaced by one that
 * hands back that address and nothing else). Bodies are strings or bytes; the answer streams.
 * Redirects are never followed: with `redirect: "error"` a 3xx is an error, as fetch would make it.
 */
export function createStackFetch(options: StackAddressOptions): typeof fetch {
  return (async (input: string | URL | Request, init: RequestInit = {}) => {
    const url = new URL(typeof input === "string" || input instanceof URL ? input : input.url);
    if (url.protocol !== "http:") throw new StackAddressError(`the ${options.label} address must be plain http on the stack network`);
    const signal = init.signal ?? undefined;
    if (signal?.aborted) throw signal.reason ?? new DOMException("aborted", "AbortError");
    const pinned = await untilStopped(checkStackAddress(url.hostname, options), signal);
    if (signal?.aborted) throw signal.reason ?? new DOMException("aborted", "AbortError");
    const body = init.body;
    if (body !== undefined && body !== null && typeof body !== "string" && !(body instanceof Uint8Array)) {
      throw new StackAddressError(`the ${options.label} client sends strings or bytes only`);
    }
    const headers = new Headers(init.headers);
    return await new Promise<Response>((resolve, reject) => {
      let current: import("node:http").IncomingMessage | undefined;
      const request = httpRequest(
        {
          host: url.hostname.replace(/^\[|\]$/g, ""),
          port: Number(url.port || 80),
          path: `${url.pathname}${url.search}`,
          method: init.method ?? "GET",
          headers: Object.fromEntries(headers.entries()),
          // The connection goes to the checked addresses, tried in turn: no second lookup, whatever
          // DNS says now.
          lookup: ((_hostname: string, lookupOptions: { all?: boolean }, callback: (...args: unknown[]) => void) => {
            if (lookupOptions?.all) callback(null, pinned.addresses.map((entry) => ({ address: entry.address, family: entry.family })));
            else callback(null, pinned.address, pinned.family);
          }) as unknown as RequestOptions["lookup"],
          // Try each address in turn (Node's own option; not in every @types/node release).
          ...({ autoSelectFamily: true } as object),
          agent: false,
        },
        (response) => {
          current = response;
          response.on("close", () => signal?.removeEventListener("abort", abort));
          const status = response.statusCode ?? 0;
          if (status >= 300 && status < 400 && init.redirect === "error") {
            response.destroy();
            reject(new TypeError(`the ${options.label} answered with a redirect, which is not followed`));
            return;
          }
          // A status a Response can't carry is this call's error, never an exception in Node's
          // callback (which would end the gateway).
          if (status < 200 || status > 599) {
            response.destroy();
            reject(new TypeError(`the ${options.label} answered with status ${status}, which is not an answer`));
            return;
          }
          const nullBody = status === 204 || status === 205 || status === 304 || (init.method ?? "GET").toUpperCase() === "HEAD";
          // A body-less answer is read to its end, so the connection closes and the stop listener goes.
          if (nullBody) response.resume();
          try {
            resolve(new Response(nullBody ? null : (Readable.toWeb(response) as ReadableStream<Uint8Array>), { status, headers: toHeaders(response.headers) }));
          } catch (error) {
            response.destroy();
            reject(error instanceof Error ? error : new TypeError(String(error)));
          }
        },
      );
      // A stop mid-answer ends the answer's stream too, not only the request.
      const abort = () => {
        const reason = signal?.reason instanceof Error ? signal.reason : new DOMException("aborted", "AbortError");
        current?.destroy(reason);
        request.destroy(reason);
      };
      signal?.addEventListener("abort", abort, { once: true });
      request.on("error", (error) => {
        signal?.removeEventListener("abort", abort);
        reject(error);
      });
      if (body !== undefined && body !== null) request.end(body);
      else request.end();
    });
  }) as typeof fetch;
}
