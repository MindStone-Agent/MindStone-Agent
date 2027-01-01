/**
 * The gateway's inbound rule in per-agent mode (#396, R28; plan v1.2 2.5.3): the gateway's port is closed to
 * sandboxes. On the server's `connection` event, before anything is read, a connection is closed unless its local
 * address is loopback or an address of an interface that carries the gateway's default route (the stack's `app`
 * network). With no default route anywhere, only loopback is served. Shared mode doesn't use it.
 */

import { networkInterfaces } from "node:os";
import type { Server } from "node:http";
import type { Socket } from "node:net";
import { systemSurroundings, type StackInterface, type StackSurroundings } from "@mindstone-agent/core";

const plain = (address: string): string => address.replace(/^::ffff:/i, "").replace(/%.*$/, "");
const isLoopback = (address: string): boolean => {
  const a = plain(address);
  return a === "::1" || /^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$/.test(a);
};

const systemInterfaceList = (): StackInterface[] =>
  Object.entries(networkInterfaces()).flatMap(([name, entries]) => (entries ?? []).map((entry) => ({ address: entry.address, netmask: entry.netmask, family: entry.family, cidr: entry.cidr, name, internal: entry.internal })));

/** The local addresses the gateway serves on: those of the interfaces that carry its default route. */
export function inboundAddresses(interfaces: StackInterface[], surroundings: StackSurroundings): Set<string> {
  const routed = new Set(surroundings.defaultRouteInterfaces);
  return new Set(interfaces.filter((entry) => entry.name !== undefined && routed.has(entry.name)).map((entry) => plain(entry.address)));
}

/** Whether a connection that arrived on `localAddress` is served. */
export function inboundAllowed(localAddress: string | undefined, allowed: Set<string>): boolean {
  if (!localAddress) return false;
  return isLoopback(localAddress) || allowed.has(plain(localAddress));
}

/** Closes, on arrival, every connection the rule doesn't serve. */
export function guardInbound(server: Server, options: { interfaces?: () => StackInterface[]; surroundings?: () => StackSurroundings; log?: (line: string) => void } = {}): void {
  const interfaces = options.interfaces ?? systemInterfaceList;
  const surroundings = options.surroundings ?? (() => systemSurroundings());
  const log = options.log ?? ((line: string) => console.warn(line));
  let cached: { at: number; allowed: Set<string> } | undefined;
  const allowedNow = (): Set<string> => {
    const at = Date.now();
    if (!cached || at - cached.at > 10_000) cached = { at, allowed: inboundAddresses(interfaces(), surroundings()) };
    return cached.allowed;
  };
  const told = new Set<string>();
  server.on("connection", (socket: Socket) => {
    if (inboundAllowed(socket.localAddress, allowedNow())) return;
    const where = plain(socket.localAddress ?? "unknown");
    if (!told.has(where)) {
      told.add(where);
      log(`[mindstone] a connection to the gateway on ${where} was closed: in per-agent sandbox mode the gateway serves only loopback and its default-route interface`);
    }
    socket.destroy();
  });
}
