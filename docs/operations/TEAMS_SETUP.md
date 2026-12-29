# Setting up Microsoft Teams

This is the Admin's guide to connecting MindStone to Microsoft Teams ([#405](https://github.com/MindStone-Agent/MindStone-Agent/issues/405)). The MindStone side is
done in the Console: **Settings > Microsoft Teams**, or the connector step of guided setup, plus one
file on the gateway host if you keep the client secret out of the browser, or two (a certificate and its
key, with a line in the gateway's config) if the app uses a certificate instead of a secret. The Microsoft side is done
in the Microsoft Entra admin center, the Azure portal and the Teams admin center, and nothing in
MindStone creates or changes anything there.

The connector itself, and why it works the way it does, is in
[TEAMS_CONNECTOR_DESIGN.md](https://github.com/MindStone-Agent/MindStone-Agent/blob/main/docs/operations/TEAMS_CONNECTOR_DESIGN.md) and [CONNECTORS.md](https://github.com/MindStone-Agent/MindStone-Agent/blob/main/docs/operations/CONNECTORS.md). Its state
today: tested against a local stub of Microsoft's Bot Connector, not yet in a real tenant (the live
test is [#405](https://github.com/MindStone-Agent/MindStone-Agent/issues/405) part 2). It answers messages; it doesn't start conversations. Replies are plain text with
basic markdown. When a turn puts a network, connector-action or rename request up for approval, an Owner whose Teams is linked to a MindStone Admin also gets a card with Approve and Reject, unless replies wait for approval (see [Using it in Teams](#using-it-in-teams)).

Each Microsoft step below cites the Microsoft Learn page it follows (read on 2026-12-08 and
2026-12-10). Microsoft renames menus from time to time, and its own pages sometimes use
different labels for the same setting (this guide notes the ones we found). When a label here doesn't
match what you see, the cited page is the one to follow.

## What you need

- **A Microsoft 365 tenant** and people in it with the roles in the table below.
- **An Azure subscription** to create the Azure Bot resource in.
- **A public host name with HTTPS** that reaches the MindStone gateway host, for one path only:
  `/api/messages`. Microsoft's servers send each message there. The reverse proxy that serves it runs
  on the gateway host itself, because the gateway listens on `127.0.0.1` only (step 7).
- **Outbound HTTPS from the gateway host** to three Microsoft hosts, plus the SharePoint host a file sent in a 1:1 chat is downloaded from and the hosts an image or file download is redirected to (step 7, "Outbound access").
- **Teams users to test with**, each with a license that includes Teams (step 9).

| Step | Who can do it | Source |
|---|---|---|
| 1, 2. Register the app and add a client secret or a certificate | At least **Application Developer** in Microsoft Entra ID, as the app's owner; **Application Administrator** or **Cloud Application Administrator** manage any app's credentials | [Register an app](https://learn.microsoft.com/en-us/entra/identity-platform/quickstart-register-app); [Add and manage app credentials](https://learn.microsoft.com/en-us/entra/identity-platform/how-to-add-credentials) |
| 3. Read the tenant ID | Whoever registered the app (step 1), from the app's **Overview** page; or at least **Global Reader**, for the Entra admin center path | [Register an app and create a service principal](https://learn.microsoft.com/en-us/entra/identity-platform/howto-create-service-principal-portal); [How to find your tenant ID](https://learn.microsoft.com/en-us/entra/fundamentals/how-to-find-tenant) |
| 4 to 6. Create and configure the Azure Bot | **Contributor** on the subscription, or on the resource group you create it in | [Azure Bot Service security FAQ](https://learn.microsoft.com/en-us/azure/bot-service/security-faq?view=azure-bot-service-4.0) |
| 8. Change the Teams custom app settings and setup policies, upload an app for the organization | **Teams Administrator** | [Manage your apps](https://learn.microsoft.com/en-us/microsoftteams/manage-apps); [Manage custom app policies and settings](https://learn.microsoft.com/en-us/microsoftteams/teams-custom-app-policies-and-settings) |
| 8. Upload the app for yourself | A user whose setup policy allows custom app upload | [Upload your custom app](https://learn.microsoft.com/en-us/microsoftteams/platform/concepts/deploy-and-publish/apps-upload) |
| 9. Read people's object IDs | Any member user, unless your tenant restricts reading other users | [Default user permissions](https://learn.microsoft.com/en-us/entra/fundamentals/users-default-permissions); [Find tenant ID, domain name, user object ID](https://learn.microsoft.com/en-us/partner-center/account-settings/find-ids-and-domain-names) |
| 9. Assign Teams licenses to test users | At least **License Administrator** or **User Administrator** | [Assign licenses to users](https://learn.microsoft.com/en-us/microsoft-365/admin/manage/assign-licenses-to-users) |
| 10, 11 and "Removing it": MindStone | A Console Admin with advanced settings on, and shell access to the gateway host for the file route and the certificate route | This repository |

## 1. Register a single-tenant app in Microsoft Entra ID

The app registration is the bot's identity.

1. Sign in to the [Microsoft Entra admin center](https://entra.microsoft.com) as at least an
   Application Developer and go to **Entra ID > App registrations > New registration**.
2. Give it a name (people can see it), and under **Supported account types** choose
   **Single tenant only - &lt;your tenant&gt;**. MindStone accepts messages from your own tenant only.
3. Select **Register**. On the app's **Overview** page, copy the **Application (client) ID**: this is
   the **App ID** in the Console.

Source: [Register an app in Microsoft Entra ID](https://learn.microsoft.com/en-us/entra/identity-platform/quickstart-register-app).

## 2. Create a client secret, or upload a certificate

The app needs one credential: a client secret (below), or a certificate (the next section), which
Microsoft recommends for production. MindStone uses one or the other, never both.

1. In the app registration, go to **Certificates & secrets > Client secrets > New client secret**.
2. Add a description and choose an expiry. Secrets last at most 24 months, and Microsoft recommends
   less than 12. Put the expiry date in your calendar: when it passes, Teams stops working until you
   store a new secret.
3. Select **Add** and copy the secret's **Value** at once into a password manager. Microsoft never
   shows it again after you leave the page.

You give it to MindStone in step 10.

**Client secrets and production.** Microsoft's page says client secrets "are less secure than
certificate or federated credentials and therefore should **not be used** in production
environments". MindStone supports a certificate ([#480](https://github.com/MindStone-Agent/MindStone-Agent/issues/480), next section); federated credentials and
managed identities are not supported yet. If you use a secret, keep its expiry short, let MindStone keep
it only in the gateway host's secret file (step 10; both routes put it there), keep your own copy in
your password manager, and rotate it before it expires.

Source: [Add and manage app credentials](https://learn.microsoft.com/en-us/entra/identity-platform/how-to-add-credentials).

### A certificate instead of a secret (recommended for production)

With a certificate, MindStone never sends a secret: for each token it signs a short-lived assertion
with the certificate's private key (PS256, valid for 5 minutes), and Entra checks it against the
certificate you uploaded. The private key stays on the gateway host.

**What MindStone needs:**
- an RSA key of at least 2048 bits (EC keys aren't supported), as an **unencrypted** PEM file;
- the certificate, as a PEM file (it may be the same file as the key);
- a certificate that is valid now. The doctor warns 30 days before it ends.

**Where the certificate comes from.** Microsoft's page: "For testing purposes, you can create a
self-signed certificate and configure your apps to authenticate with it. However, **in production**,
you should purchase a certificate signed by a well-known certificate authority, then use Azure Key
Vault to manage certificate access and lifetime." Export the certificate and its key as PEM from
wherever you keep them. To make a self-signed one for a test, on any machine with OpenSSL:

```bash
(umask 077; openssl req -x509 -newkey rsa:3072 -nodes -keyout teams.key -out teams.crt -days 180 -subj "/CN=MindStone Teams")
```

`-nodes` leaves the key unencrypted, which MindStone needs, and `umask 077` keeps `teams.key` readable
only by you (some OpenSSL builds write it readable by everyone otherwise) until it is on the gateway
host (step 10, Route 3).

**Upload the certificate (never the key) to the app registration:**
1. In the Microsoft Entra admin center, in **App registrations**, select your app.
2. Select **Certificates & secrets** > **Certificates** > **Upload certificate**.
3. Select the certificate file. Microsoft accepts "*.cer*, *.pem*, *.crt*". Select **Add**.

Entra lists the certificate with its **Thumbprint** and end date. To check that the file on the gateway
host is the one you uploaded, compare that thumbprint with what
`openssl x509 -in teams.crt -noout -fingerprint -sha1` prints, without the colons. (The doctor shows
the certificate's SHA-256 thumbprint, the one the assertion names, which is a different value.)

Source: [Add and manage app credentials](https://learn.microsoft.com/en-us/entra/identity-platform/how-to-add-credentials); [Certificate credentials](https://learn.microsoft.com/en-us/entra/identity-platform/certificate-credentials).

## 3. Find your tenant ID

On the app registration's **Overview** page from step 1, copy **Directory (tenant) ID**. Or sign in to
the Microsoft Entra admin center as at least a Global Reader, go to **Entra ID > Overview >
Properties** and copy **Tenant ID**. This is the **Tenant ID** in the Console, and you enter it again
when you create the Azure Bot (step 4), whose **Configuration** page shows it afterwards as **App
Tenant ID**. Activities from any other tenant are refused.

Sources: [Register an app and create a service principal](https://learn.microsoft.com/en-us/entra/identity-platform/howto-create-service-principal-portal) ("On the app's overview page, copy the Directory (tenant) ID value");
[How to find your tenant ID](https://learn.microsoft.com/en-us/entra/fundamentals/how-to-find-tenant);
[Create an Azure Bot resource](https://learn.microsoft.com/en-us/azure/bot-service/abs-quickstart?view=azure-bot-service-4.0) ("To get your app or tenant ID").

## 4. Create the Azure Bot resource with that app

You need the **Contributor** role on the subscription (to create a new resource group) or on an
existing resource group (to create the bot in it).

1. In the [Azure portal](https://portal.azure.com), select **Create a resource**, search for `bot`,
   choose the **Azure Bot** card, and select **Create**.
2. Under **Project details**:
   - **Subscription**: the one that will hold the bot.
   - **Resource group**: we suggest a new one used only for this bot, so removing it later is one
     deletion (see [Removing it](#removing-it)).
   - **Data residency**: global or local. Microsoft says "the local data residency feature is
     available for resources in the "westeurope" and "centralindia" region"
     ([Create an Azure Bot resource](https://learn.microsoft.com/en-us/azure/bot-service/abs-quickstart?view=azure-bot-service-4.0)).
   - **Pricing tier**, if the form asks: Microsoft lists Microsoft Teams as a standard channel, and its
     [pricing page](https://azure.microsoft.com/en-us/pricing/details/bot-services/) lists unlimited
     standard-channel messages on the S1 tier in every region, and on the Free tier only in some (the
     page shows the Free tier as N/A in the others, US Government among them); the tiers differ in
     premium-channel messages, which this connector doesn't use. Check that page, for your region,
     before you choose.
3. Under **Microsoft App ID**, choose the **single-tenant** app type and **use the existing app
   registration** from step 1 (its app ID and your tenant ID). Microsoft deprecated creating new
   multi-tenant bots after July 31, 2025, and MindStone doesn't use them.
4. Select **Review + create**, then **Create**, then **Go to resource**.

Sources: [Create an Azure Bot resource](https://learn.microsoft.com/en-us/azure/bot-service/abs-quickstart?view=azure-bot-service-4.0);
the role is from the [Azure Bot Service security FAQ](https://learn.microsoft.com/en-us/azure/bot-service/security-faq?view=azure-bot-service-4.0).

## 5. Set the messaging endpoint

In the Azure Bot resource, open **Configuration** and set **Messaging endpoint** to:

```
https://<your public host>/api/messages
```

Select **Apply**. Microsoft's Bot Connector sends every Teams message for the bot to this address.

Source: [Configure bot settings](https://learn.microsoft.com/en-us/azure/bot-service/bot-service-manage-settings?view=azure-bot-service-4.0).

## 6. Turn on the Microsoft Teams channel

In the Azure Bot resource, open **Channels** and select **Microsoft Teams**. Read and accept the
terms, choose your cloud environment on the **Messaging** tab, and select **Apply**.

If your tenant is in GCC, Teams sends messages from GCC's Bot Connector host. In the Console, open
**Advanced** and list that cloud's host under **Service URLs**:

| Cloud | Service URL to list |
|---|---|
| Public (default) | `https://smba.trafficmanager.net/` |
| GCC | `https://smba.infra.gcc.teams.microsoft.com/` |

List the host's root, as above. Microsoft's proactive-messaging page gives these hosts with a `/teams`
path, but the service URL in each incoming message carries a region path (`/amer/`, `/emea/` and
others) and an entry matches only URLs under its own path, so an entry with a path refuses replies
from other regions. The gateway saves one with a warning, and the card shows that warning under
"The gateway saved them with these notes".

With nothing listed, the connector allows `https://smba.trafficmanager.net/` (the public cloud).
The gateway accepts only https URLs on these hosts, with no port, query or fragment, because replies
carry the bot's token to whatever URL is listed.

**GCC High and DoD are not supported yet.** Those clouds need other Microsoft hosts for the token
(`login.microsoftonline.us`), the token's scope and issuer (`api.botframework.us`) and the signing keys
(`login.botframework.azure.us`), and the connector uses the commercial cloud's. Their replies would also
come from other Bot Connector hosts, which **Service URLs** doesn't accept yet. A setting that switches
these for a cloud is on the roadmap.

Sources: [Connect a bot to Microsoft Teams](https://learn.microsoft.com/en-us/azure/bot-service/channel-connect-teams?view=azure-bot-service-4.0);
the service URLs are from [Send proactive messages](https://learn.microsoft.com/en-us/microsoftteams/platform/bots/how-to/conversations/send-proactive-messages);
the GCC High and DoD hosts are from [Deploy bots to Azure Government and Office 365 GCC High](https://learn.microsoft.com/en-us/azure/bot-service/how-to-deploy-gov-cloud-high?view=azure-bot-service-4.0).

## 7. Expose only `/api/messages` through a reverse proxy on the gateway host

Microsoft's servers must reach `https://<your public host>/api/messages`, and that request must arrive
at the MindStone gateway. Nothing else on the gateway should be reachable from the internet.

**Which host serves it: the gateway host.** The gateway listens on `127.0.0.1` only, so the reverse
proxy that terminates HTTPS runs on the same machine as the gateway and forwards to it there:

| Install | Gateway address on the host | Notes |
|---|---|---|
| Docker stack | `127.0.0.1:19789` (or the port `MINDSTONE_GATEWAY_PORT` sets) | The Console is on `127.0.0.1:3080` (or the Console port the installer's summary gave; use it in the Caddy example below) ([STACK_DEPLOYMENT.md](https://github.com/MindStone-Agent/MindStone-Agent/blob/main/docs/operations/STACK_DEPLOYMENT.md) section 3). |
| Native install | `127.0.0.1:19789` (or the port you chose: [README](https://github.com/MindStone-Agent/MindStone-Agent/blob/main/README.md), "Using another port") | Run the proxy on the machine where `mindstone gateway` runs. |

Microsoft doesn't publish a fixed list of addresses its service connects from, so you can't limit
`/api/messages` to Microsoft's IP addresses
([Azure Bot Service security FAQ](https://learn.microsoft.com/en-us/azure/bot-service/security-faq?view=azure-bot-service-4.0)).
The gateway checks every request itself (below).

**Before you start, for the certificate.** To obtain a public certificate by itself, Caddy needs,
among other things, the host name's DNS A/AAAA records pointing at the gateway host and ports 80 and
443 open to it from outside ([Caddy automatic HTTPS](https://caddyserver.com/docs/automatic-https)). So: create the DNS
record, open 80 and 443 in the host's firewall (and any cloud firewall in front of it), then start the
proxy.

### Option A: the bot on its own host name (Caddy)

A Caddy path matcher without a wildcard matches the whole path (not a prefix), without the query
string and without regard to letter case. So only a `POST` to `/api/messages` reaches the gateway, and
every other request gets `404`. Caddy also cleans and decodes the path before matching. The gateway
resolves `.` and `..` segments and then serves only `/api/messages`; a request Caddy matches in another
spelling (other letter case, `%2F` for the slash, a doubled slash) gets the gateway's own sign-in check
([Caddy request matchers](https://caddyserver.com/docs/caddyfile/matchers),
[handle](https://caddyserver.com/docs/caddyfile/directives/handle),
[log](https://caddyserver.com/docs/caddyfile/directives/log)):

```
teams.example.com {
    # Microsoft's Bot Connector POSTs here; this is the only request served.
    @teams {
        method POST
        path /api/messages
    }
    handle @teams {
        reverse_proxy 127.0.0.1:19789
    }
    handle {
        respond 404
    }
    # This block turns on access logs (leave it out if you don't want them).
    # Caddy writes the Authorization header as REDACTED by default; the filter
    # removes it entirely, in case log_credentials is ever turned on.
    log {
        format filter {
            request>headers>Authorization delete
        }
    }
}
```

### Option B: sharing the Console's host name (Caddy)

The Console has its own `GET /api/messages`, so route only `POST /api/messages` to the gateway and send
everything else, that `GET` included, to the Console (3080 here: use your Console port, and your gateway port in place of 19789, if the installer chose others):

```
console.example.com {
    @teams {
        method POST
        path /api/messages
    }
    handle @teams {
        reverse_proxy 127.0.0.1:19789
    }
    handle {
        reverse_proxy 127.0.0.1:3080
    }
    # This block turns on access logs (leave it out if you don't want them).
    # Caddy writes the Authorization header as REDACTED by default; the filter
    # removes it entirely, in case log_credentials is ever turned on.
    log {
        format filter {
            request>headers>Authorization delete
        }
    }
}
```

The messaging endpoint in step 5 is then `https://console.example.com/api/messages`. The Console's own
settings for its public address are in [STACK_DEPLOYMENT.md](https://github.com/MindStone-Agent/MindStone-Agent/blob/main/docs/operations/STACK_DEPLOYMENT.md) section 3.

### Rate limiting

Anyone on the internet can send requests to the path, and each one costs the gateway a token check, so
rate-limit it at the proxy if you can. Caddy's standard build has no rate-limit directive
([Caddyfile directives](https://caddyserver.com/docs/caddyfile/directives)). nginx has one built in.
An nginx example for Option A, with your own certificate files; the rate is an example to adjust to
your traffic:

```nginx
# In the http block:
limit_req_zone $binary_remote_addr zone=teams:10m rate=10r/s;

server {
    listen 443 ssl;
    server_name teams.example.com;
    ssl_certificate     /path/to/fullchain.pem;
    ssl_certificate_key /path/to/privkey.pem;

    location = /api/messages {
        limit_except POST { deny all; }
        limit_req zone=teams burst=20 nodelay;
        limit_req_status 429;
        proxy_pass http://127.0.0.1:19789;
    }
    location / {
        return 404;
    }
}
```

nginx's default access log format doesn't include the `Authorization` header; if you define your own
format, leave it out
([limit_except](https://nginx.org/en/docs/http/ngx_http_core_module.html#limit_except),
[limit_req](https://nginx.org/en/docs/http/ngx_http_limit_req_module.html),
[log format](https://nginx.org/en/docs/http/ngx_http_log_module.html)).

### What the gateway does at that path

Every request needs a valid Bot Connector token, from your tenant, naming an allowed service URL.
Anything else is refused and counted as **rejected** on the Console's status panel, with the latest
reason. The path is served only while the connector runs; before it starts (or when it failed to
start) the gateway's own authentication answers instead.

This is separate from people reaching the Console in a browser, which is
[STACK_DEPLOYMENT.md](https://github.com/MindStone-Agent/MindStone-Agent/blob/main/docs/operations/STACK_DEPLOYMENT.md) section 3 today and browser access ([#389](https://github.com/MindStone-Agent/MindStone-Agent/issues/389)) later. Keep the
two apart: send only `POST /api/messages` to the gateway, and don't expose the gateway's other paths.

### Outbound access

The connector makes HTTPS requests (port 443) from the gateway host to:

| Host | Why | When |
|---|---|---|
| `login.microsoftonline.com` | The bot's token, from your tenant's Entra token endpoint; with a certificate, also a file token, from the file's tenant's endpoint | At startup, before replies (the token is kept until shortly before it expires), and on every **Test**; with a certificate, for a file sent in a 1:1 chat (kept the same way, per file host and tenant) |
| `login.botframework.com` | Microsoft's signing keys, to check the token on each incoming request | At startup; again when a request arrives and the keys are more than a day old; and at most every 5 minutes when a request names a key it doesn't know. Keys more than two days old aren't trusted. |
| `smba.trafficmanager.net` (or `smba.infra.gcc.teams.microsoft.com` in GCC) | Sending each reply to the conversation, and downloading an image sent in a message | For every reply, and for each image a message carries |
| The SharePoint host the file is on (`*.sharepoint.com`, normally your tenant's) | Downloading a file sent in a 1:1 chat | For each text file a 1:1 message carries (with a client secret, only one whose address is pre-authorized) |

If the first two can't be reached, the connector doesn't start, and the status panel shows the error.
If the third can't be reached, replies are retried and then given up ([CONNECTORS.md](https://github.com/MindStone-Agent/MindStone-Agent/blob/main/docs/operations/CONNECTORS.md), "Delivery
queue"). The token, key and reply requests don't follow redirects. An image or file download follows up to 5
https redirects to the host that holds it, each host checked (see [Using it in Teams](#using-it-in-teams)). On a
network with an outbound allow-list, allow these hosts and the hosts those downloads are redirected to. In the Docker stack, the sandbox's egress allow-list doesn't apply to the gateway: it is
the host's or the network's firewall that has to allow them.

Microsoft's own firewall list for Azure Bot Service is wider (it also names `*.botframework.com` and
the Windows sign-in hosts) because it covers its SDKs and other channels
([Azure Bot Service security FAQ](https://learn.microsoft.com/en-us/azure/bot-service/security-faq?view=azure-bot-service-4.0)).
The hosts above, and the hosts an image or file download is redirected to, are what this connector uses.

## 8. Install the app in Teams

People can't chat with an Azure bot until it is part of a Teams app.

1. **Make the app package.** In the [Developer Portal for Teams](https://dev.teams.microsoft.com),
   select **Apps > + New app**, give it a name and select **Add**. Fill in the basic information and
   icons, then under **Configure > App features** add a **Bot** and identify it by the app ID from step
   1 (in the manifest, `bots[].botId` must be the bot's Microsoft App ID). Choose the scopes you want:
   `personal` (1:1 chats), `groupChat` and `team`. Then either **Publish to org** from the Developer
   Portal, or download the app package (a zip of `manifest.json` and a color and an outline icon).
   **To let people send files to the bot in a 1:1 chat** (#785), set `"supportsFiles": true` on the bot
   (`bots[]`). Without it Teams doesn't show the attach control in a 1:1 chat with the bot. Microsoft's dates
   for file downloads ([Send and receive files](https://learn.microsoft.com/en-us/microsoftteams/platform/bots/how-to/bots-filesv4),
   last updated December 12, 2026):
   - **From January 15, 2027,** also declare the resource-specific permission `File.ReadSelected.User`
     under `authorization.permissions.resourceSpecific`:
     `"authorization": { "permissions": { "resourceSpecific": [ { "name": "File.ReadSelected.User", "type": "Application" } ] } }`.
     Before that date Teams rejects a manifest that
     declares it ("users can't install your app, and users who already have it stay on the previous
     version"), so don't add it earlier. An app set up before January 15 adds it and is published again
     after that date, and by March 1, 2027 (Microsoft: "Publish the updated manifest worldwide by March 1, 2027").
   - **From March 1, 2027,** a file download needs a token from a certificate, a federated identity
     credential or a managed identity: "a token acquired with a client secret gets HTTP 401". With the
     certificate (#480), the gateway downloads each file with an app-only file token from that certificate
     (#837), which also needs the `File.ReadSelected.User` permission above. With a client secret it asks
     for no file token and downloads only pre-authorized addresses, which Microsoft accepts without a token
     until that date. So for any install that will take files, set up the certificate rather than the
     client secret.
   - Microsoft doesn't support files sent to a bot in GCC High, DoD or Teams operated by 21Vianet; there,
     the bot answers a file with the line that it couldn't be downloaded.
   In GCC the Developer Portal runs only as an app inside Teams, not as a website; it isn't available
   in GCC High, DoD or Teams operated by 21Vianet.
2. **Allow custom apps (Teams Administrator).** In the [Teams admin center](https://admin.teams.microsoft.com):
   - **Org-wide:** **Teams apps > Manage apps**, then **Actions > Org-wide app settings**, and under
     **Custom apps** turn the setting on, then **Save**. Microsoft's pages use two labels for it:
     **Let users install and use available apps by default**
     ([Manage your apps](https://learn.microsoft.com/en-us/microsoftteams/manage-apps)) and
     **Let users interact with custom apps in preview**
     ([Manage custom app policies and settings](https://learn.microsoft.com/en-us/microsoftteams/teams-custom-app-policies-and-settings)).
     Microsoft says these settings take effect after a few hours.
   - **Per user (only for the one-person upload below):** **Teams apps > Setup policies**, **Add** a
     policy (or select one and **Edit**), turn on **Upload custom apps**, **Save**, and assign the
     policy to the people who will upload. A new policy, rather than editing the global one, keeps
     the change to those people and is easy to remove.
   - **Per team (only to upload into a team):** the team's **Allow members to upload custom apps**
     setting, unless the person uploading is a team owner.
3. **Upload it.**
   - For a quick test by one person: in Teams, **Apps > Manage your apps > Upload an app > Upload a
     custom app**, choose the zip, and select **Add**. This needs the settings above. Custom app upload
     isn't available in GCC High, DoD or Teams operated by 21Vianet.
   - For your organization: a Teams Administrator uploads the zip in the Teams admin center,
     **Teams apps > Manage apps > Upload new app** (or **Actions > Upload new app**). Microsoft says
     it is available to people after a few hours.
4. **Install it for people (optional).** An admin can preinstall the app so users don't have to add
   it. If your tenant uses app centric management: **Teams apps > Manage apps**, select the app,
   **Edit installs** (or **Users and groups > Installs > Install app**). Otherwise: **Teams apps >
   Setup policies**, edit a policy, and under **Installed apps** select **Add apps**. Policy changes
   can take a few hours. Microsoft is moving installs to app centric management: once it is generally
   available, installs through setup policies become read-only, with no new additions.

Sources: [Developer Portal for Teams](https://learn.microsoft.com/en-us/microsoftteams/platform/concepts/build-and-test/teams-developer-portal),
[Manage apps with Developer Portal](https://learn.microsoft.com/en-us/microsoftteams/platform/concepts/build-and-test/manage-your-apps-in-developer-portal),
[the manifest's bots object](https://learn.microsoft.com/en-us/microsoft-365/extensibility/schema/root-bots),
[Package your app](https://learn.microsoft.com/en-us/microsoftteams/platform/concepts/build-and-test/apps-package),
[Upload your custom app](https://learn.microsoft.com/en-us/microsoftteams/platform/concepts/deploy-and-publish/apps-upload),
[Manage your apps](https://learn.microsoft.com/en-us/microsoftteams/manage-apps),
[Manage custom app policies and settings](https://learn.microsoft.com/en-us/microsoftteams/teams-custom-app-policies-and-settings),
[Preinstall Teams apps](https://learn.microsoft.com/en-us/microsoftteams/install-teams-apps),
[App setup policies](https://learn.microsoft.com/en-us/microsoftteams/teams-app-setup-policies).

## 9. Find the people allowed to use it, and set up test users

MindStone answers only the people you list, by their Microsoft Entra **object ID** (a GUID). Email
addresses and user principal names don't work: a Teams message carries the object ID, not the
address.

For each person: in the [Azure portal](https://portal.azure.com), **Microsoft Entra ID > Users**,
search for them, select their name, and copy **Object ID** from the **Basic info** section of their
profile.

In the Console, put your own object ID under **Owners** (an owner's 1:1 chat gets the owner's
context, as on the other connectors) and anyone else under **Others allowed**. Messages from anyone
not listed get no reply and are counted as **denied**.

**To test it,** use at least three Teams users: an owner, a person under **Others allowed**, and a
person you don't list (to see **denied** work). Each needs a Teams license: Microsoft says that,
except for joining meetings anonymously, "each user in your organization must have a Teams license
before they can use Teams" ([Manage user access to Teams](https://learn.microsoft.com/en-us/microsoftteams/user-access)).
Licenses are assigned in the Microsoft 365 admin center (**Users > Active users**, the user, **Licenses
and Apps**) by at least a License Administrator or User Administrator
([Assign licenses to users](https://learn.microsoft.com/en-us/microsoft-365/admin/manage/assign-licenses-to-users)).

Source: [Find tenant ID, domain name, user object ID](https://learn.microsoft.com/en-us/partner-center/account-settings/find-ids-and-domain-names).

## 10. Give MindStone the client secret (or the certificate)

With a certificate, skip to Route 3.

The gateway reads the client secret from one file: `secrets/teams-app.secret` under its data folder.
There are two ways to put it there.

### Route 1: write the file on the gateway host (keeps the secret out of the browser)

Where the file lives:

| Install | Data folder | The secret file |
|---|---|---|
| Docker stack | `/home/node/.mindstone-agent/data` inside the `gateway` container (the stack's `gateway-runtime` volume) | `/home/node/.mindstone-agent/data/secrets/teams-app.secret` |
| Native install | `<checkout>/.runtime/mindstone`, unless `MINDSTONE_AGENT_DATA_DIR` says otherwise | `<data folder>/secrets/teams-app.secret` |

What the gateway needs:

- The file holds the secret's value. Spaces and line breaks around it are ignored. An empty file
  counts as missing.
- Owned by the user the gateway runs as (`node`, uid 1000, in the Docker image), mode `600`, in a
  `secrets` folder with mode `700`. The gateway still reads a file that others can read, but warns
  about it ("chmod 600 recommended") in the Console's system details (**Settings**, **Show
  configuration, system details, secrets and restart**) and in `mindstone status --json` (in the
  Docker stack, `docker compose exec gateway ./scripts/mindstone status --json`).

Write it without the secret appearing on screen or in your shell history. In a terminal on the gateway
host (not a chat window or a shared screen):

```bash
# Docker stack: run from the install folder (~/.mindstone-stack unless you chose another).
cd ~/.mindstone-stack
docker compose exec gateway sh -c 'umask 077; mkdir -p /home/node/.mindstone-agent/data/secrets; stty -echo; head -n 1 > /home/node/.mindstone-agent/data/secrets/teams-app.secret; stty echo; echo'
```

Paste the secret and press Enter; nothing is shown while you paste. Then check, without printing the
file:

```bash
docker compose exec gateway ls -ld /home/node/.mindstone-agent/data/secrets /home/node/.mindstone-agent/data/secrets/teams-app.secret
```

The folder should show `drwx------ ... node node` and the file `-rw------- ... node node`.

On a native install, run the same idea as the user who runs the gateway:

```bash
mkdir -p -m 700 <data folder>/secrets
(umask 077; stty -echo; head -n 1 > <data folder>/secrets/teams-app.secret; stty echo; echo)
ls -ld <data folder>/secrets <data folder>/secrets/teams-app.secret
```

**Then point the config at the file.** The Microsoft Teams card can't do this step: it records the
secret file only when you type a secret into it. Without a secret typed, it saves only when the config
already names one. So add the reference first, with Teams off:

- **From the Console:** **Settings**, turn **Advanced settings** on, open **Show configuration, system
  details, secrets and restart**, then **Configuration**, and choose the `channels` section. Add this
  key (keep everything else as it is; if a `teams` key exists, add only `tokenFile` to it) and save:

  ```json
  "teams": { "enabled": false, "tokenFile": "secrets/teams-app.secret" }
  ```

  This is the one value for the secret's location that the Console may save.
- **Or on a native install,** add the same key under `channels` in `<data folder>/config.json`.

Reload Settings. The card's **Client secret** line now reads "A client secret is set." Leave the
field empty in step 11.

### Route 2: paste it into the Console

In the Microsoft Teams card, paste the secret into **Client secret** and save (step 11). The Console
sends it to the gateway, which stores it as `secrets/teams-app.secret` (mode `600`, folder `700`) and
points the config at it. The field is emptied as it is sent, and the secret is never shown again.

### What the card's secret line tells you

"A client secret is set." means the config names a secret file. It doesn't open the file, so it says
the same when the file is missing, empty or holds an old value. (When the config names only an
environment variable, the line reads "The client secret is set on the gateway host." instead.)
**Test** (step 11) is what checks that the secret works: it reads the file and asks Entra for a token.

### If the config also names an environment variable

`tokenEnv` (an environment variable holding the secret) is set on the gateway host only. When both
`tokenEnv` and `tokenFile` are set and the variable has a value, **the variable wins** and the file is
ignored; the file is used only when the variable is unset or empty. When you save a typed secret in
the card, the card removes `tokenEnv` so the stored file is the one used.

### Route 3: a certificate on the gateway host

The certificate and its key are files you place on the gateway host, and the config names them in two
settings that can be set there only: `certificateFile` (the certificate) and `certificateKeyFile` (its
private key). The Console can't set them, and the key never passes through the browser or the admin
API. Paths that aren't absolute are read under the data folder (the table in Route 1).

1. Put the files in a folder of their own under the data folder, the key readable only by the gateway's
   user. On the Docker stack, from the install folder:

   ```bash
   docker compose exec gateway sh -c 'umask 077; mkdir -p /home/node/.mindstone-agent/data/certs'
   docker compose cp teams.crt gateway:/home/node/.mindstone-agent/data/certs/teams.crt
   docker compose cp teams.key gateway:/home/node/.mindstone-agent/data/certs/teams.key
   docker compose exec -u root gateway sh -c 'cd /home/node/.mindstone-agent/data/certs && chown node:node teams.crt teams.key && chmod 600 teams.key'
   ```

   On a native install, copy them to `<data folder>/certs/`, then `chmod 700 <data folder>/certs` and
   `chmod 600 <data folder>/certs/teams.key`. Delete any copy of the key you no longer need.
2. Name them in `channels.teams` in the gateway's config, `config.json` in the data folder, on the host.
   Remove `tokenFile` and `tokenEnv` from the section if they are there: with both a secret and a
   certificate, the connector refuses to start and Test fails, saying "not both".

   ```json
   "teams": { "enabled": false, "certificateFile": "certs/teams.crt", "certificateKeyFile": "certs/teams.key" }
   ```

   On the Docker stack, the file is `/home/node/.mindstone-agent/data/config.json` in the `gateway`
   container, which has no text editor. This sets the two settings and removes `tokenFile` and
   `tokenEnv`, keeping the rest of the file (its owner and mode too):

   ```bash
   docker compose exec gateway node -e 'const fs=require(`fs`),f=`/home/node/.mindstone-agent/data/config.json`,c=JSON.parse(fs.readFileSync(f,`utf8`));const t=((c.channels??={}).teams??={enabled:false});delete t.tokenFile;delete t.tokenEnv;t.certificateFile=`certs/teams.crt`;t.certificateKeyFile=`certs/teams.key`;fs.writeFileSync(f,JSON.stringify(c,null,2)+`\n`)'
   ```

   On a native install, edit `<data folder>/config.json` with any editor.
3. Run the doctor (`mindstone doctor`, or the Console's doctor). Its `connector.teams.certificate` line
   says "Teams certificate is ready", with the certificate's end date and SHA-256 thumbprint, or what
   is wrong: a key file others can read or that a user other than the data folder's owner owns, or a
   certificate ending within 30 days (warnings); a client secret still in the section, a key that isn't
   the certificate's, a key under 2048 bits, an encrypted key, or a certificate that has expired
   (failures). It never shows the key. A certificate file may hold the CA's certificates too, in any
   order: the app's is the one that is the key's (of two for the same key, the one that ends last).
4. Go on to step 11. The card says "The app uses a certificate on the gateway host. No client secret
   is needed; the gateway refuses a secret beside it." in place of the **Client secret** field, and its
   test button reads **Test the app ID and certificate**. Test works with the certificate. A Console from before
   certificate support (#480) instead asks for a client secret and won't save the card: update the
   Console, or set the app ID and tenant ID in the config on the host too.

### Changing the certificate

Upload the new certificate to the app registration first (step 2), so Entra accepts both for a while.
Then replace the two files on the gateway host, under the same names. The connector reads them for each
token request and each reply, and Test each time it runs, so the new certificate is used from the next
one, with no restart. Copy each new file in under a temporary name, give it the same owner and mode as
in step 1 (on the Docker stack, as root, before the `mv`: `chown node:node` on both temporary files
and `chmod 600` on the key's. A file `docker compose cp` brings in is root's, and the `openssl` step's
`umask 077` makes the certificate mode 600 as well as the key, so the gateway's user could read
neither: a certificate or key it can't read fails every reply and the next start, and fails the
doctor), and `mv` it over the old one, so no read sees half a file. A reply sent between the two `mv`s
fails ("don't match") and the reply queue sends it again; to have no such moment at all, keep the certificate and the key in one file, name it
in both settings, and replace that one file. Check that Teams still answers (Test, then a message),
then delete the old certificate in Entra.

### Changing the secret

Create a new secret in Entra (step 2), then either rewrite the file (Route 1) or paste the new one into
the card (Route 2). **Test** uses the new secret at once; the running connector uses it from the
gateway's next restart. Restart, check that Teams still answers, then delete the old secret in Entra.

## 11. Save, test, restart

In the Console (advanced settings on), on the **Microsoft Teams** card:

1. Enter the **App ID**, **Tenant ID**, **Owners** and **Others allowed** (and **Client secret** if
   you use Route 2), and select **Save Teams settings**.
   - **The first save turns Teams on** when there was no Teams section yet (Route 2). After that, the
     **Teams is on** switch decides, so with Route 1, whose section was saved with Teams off, the save
     keeps it off.
   - Either way, nothing runs with the new settings until the gateway restarts.
2. Select **Test the app ID and secret**. The gateway asks your tenant's Entra token endpoint for a
   Bot Connector token with the saved app ID and secret: the same request the connector makes before
   it replies. A pass means the app ID, secret and tenant ID belong together; it doesn't check the
   Azure Bot, the messaging endpoint or the proxy. Test is limited to 5 a minute. If it fails, fix
   the setting it names before you restart, or turn the switch off.
3. With Route 1, turn on **Teams is on**.
4. Restart the gateway: **Settings, Advanced, Restart the gateway**, when the Console offers it, or on
   the gateway host.
5. **Check the endpoint from outside, before anyone messages the bot:**

   ```bash
   curl -i -X POST https://<your public host>/api/messages
   ```

   While the connector runs, it answers `401` with the body `{"error":"unauthorized"}`. **This check
   is itself counted:** the status panel then shows "Rejected (refused before they became messages):
   1 (latest: missing bearer token)". That one is yours, not a fault. A `401` whose body has
   `"ok":false` comes from the gateway's own sign-in check: the request reached the gateway, but the
   connector isn't running (see the status panel's last error). On an install with gateway auth off,
   the gateway answers that case with a `404` whose body has `"ok":false` instead. A timeout, a
   certificate error or any other `404` means the proxy or DNS isn't right yet (step 7).
6. Send the bot a message in Teams (a 1:1 chat is simplest; see the @mention rule below for group
   chats and channels).

### Reading the status panel

The counts start from zero each time the gateway starts.

- **Inbound messages**: text messages that passed every check on the request (token, tenant, service
  URL). This includes messages from people you haven't allowed and, if the Teams app is given
  resource-specific consent, group and channel messages that don't mention the bot (they get no
  reply).
- **Denied (sender not allowed)**: of those, the ones from someone not under **Owners** or **Others
  allowed**. A denied message is counted in both **Inbound** and **Denied**, and gets no reply.
- **Rejected (refused before they became messages)**: requests to `/api/messages` that failed the
  checks, with the latest reason. Read the reason, not only the count:

  | Latest reason | What it usually means |
  |---|---|
  | `missing bearer token`, `token malformed`, `body is not an activity` | Not from Microsoft: your own curl check, or someone probing the public path. |
  | `token audience is not this bot` | The App ID in the Console isn't the Azure Bot's app ID (steps 1 and 4). |
  | `activity tenant is not the configured tenant` | The Tenant ID in the Console is wrong (step 3). |
  | `activity serviceUrl is not allowlisted` | **Service URLs** is missing your cloud's host, or lists an entry with a path (step 6). |
  | `token signing key unknown` | A token not signed by Microsoft, or the gateway can't reach `login.botframework.com` to refresh Microsoft's keys (step 7, "Outbound access"). |

  A rising count with one of the setting reasons while people send real messages means a setting is
  wrong. A few `missing bearer token` refusals mean someone sent a request without a token.
- **Last error**: why the connector failed to start or a reply failed.

If nothing arrives at all ("Nothing has reached /api/messages since the gateway started"), check the
messaging endpoint (step 5), the DNS record and the proxy (step 7).

## Using it in Teams

- **1:1 chats** get a reply to every message from an allowed person.
- **Files in a 1:1 chat reach the agent** (#785, with `supportsFiles` in the manifest, step 8). A text file
  (.txt, .md, .csv or .json, up to 1 MB, up to 5 in one message) is read, and its text goes in front of the
  message, as the Console puts a chat attachment's text: the agent, classification and the conversation's
  history see it as they would from the Console. The file itself isn't kept. An empty file is left out, as the
  Console leaves it out; a message with only empty files and no text is answered as the Console answers a file with no
  message ("Please refer to the attached file(s)." is the turn's text). If any file in a message can't
  be read, the bot says so with one line (naming the file, except while replies wait for approval, when the
  line is the fixed text alone) and the message isn't sent to the agent:
  - "I can't read that file, ..." for a type that isn't read (a PDF or an Office file, for one), a file over
    1 MB, more than 5 files, or a downloaded image over 5 MB or that isn't a PNG, JPEG, GIF or WebP: change the file.
  - "I couldn't download that file, ..." when the download fails: send it again.
  Files in group chats and channels aren't read: Microsoft doesn't deliver them to a bot there.
- **Images pasted into a message reach the agent** (#785), in a 1:1 chat, a group chat or a channel (where the
  message mentions the bot, as for any message there). A PNG, JPEG, GIF or WebP image up to 5 MB goes to the turn
  as an image in a Console chat does: a model that reads images sees it; for a model that doesn't, the vision model
  (the Console's Models page, "Vision model") describes it, or the agent is told it can't see it. Up to 4 images in a
  message are read; the agent is told that any after the fourth weren't, as in the Console. The image itself isn't
  stored in the conversation's transcript, which holds a note where it was; a model that reads images keeps it in its
  Pi session file, as for an image in a Console chat (API_REFERENCE, "Images (#228)"). That holds for images other
  people paste in a group chat or channel the bot answers in, too. An image that can't be downloaded or read gets the same two lines
  as a file (one sent inside the message is the exception; see below). Microsoft's page ([Send and receive inline images](https://learn.microsoft.com/en-us/microsoftteams/platform/bots/how-to/agents-inline-images))
  lists receiving them in all three scopes and names no manifest setting for it. Teams can also send an image inside
  the message (a `data:` address): it is read as an image in a Console chat is, with no download, and counts toward the
  same 4; one that isn't a base64 PNG, JPEG, GIF or WebP gets a note saying why it wasn't read, and the message still
  goes to the agent, as in the Console. A message whose whole request is over 256 KB (a large image sent inside it, for one) gets no reply at all
  today: the gateway refuses the request before it can read it (#793).
- **How an image is downloaded:** from the Bot Framework service the message came from, only when the image's
  address is under the message's own service address (which must be on `allowedServiceUrls` and match the message's
  signed token), with the bot's Bot Framework token, which goes to that host only and never across a redirect to
  another. Redirects are followed and each host is checked as for a file. The address is never written to a log, the
  audit log or the conversation.
- **How a file is downloaded:** only from the address in the attachment, which must be https on a SharePoint
  host (`*.sharepoint.com`). With the certificate, the gateway asks Entra for an app-only file token for
  that host (the scope `https://<host>/.default`), in the file's tenant (the conversation's when the file
  names none), at that tenant's token endpoint, and sends it only to that host (#837). It never asks for a
  file token with a client secret: with one, only a pre-authorized address (with a `tempauth` parameter) is
  fetched, which Microsoft accepts without a token until March 1, 2027. A file token that fails or takes
  more than 5 seconds counts as none, so a pre-authorized address is still fetched. A pre-authorized address
  whose host refuses the token (HTTP 401 or 403) is fetched once more without it. Either way the gateway's
  log says so ("a file was read without a file token", with the reason), or, when the file can't be read,
  adds the reason to its line; until March 1, 2027 that line is the sign the certificate setup isn't
  complete. A token is kept until shortly before it expires (about an hour), so after you fix the app's
  permissions, a token the host refused may be used until then; restart the gateway to drop it. A file whose tenant is another organization's needs a token in that tenant, which Entra gives
  only to an app registered there too; the single-tenant app of step 1 can't get one, so after March 1,
  2027 such a file can't be downloaded. Redirects to
  the host holding the file are followed: at most 5, each https, each host checked so it isn't this machine,
  a private network or a cloud metadata address, and a token never goes to a host other than the address's
  own. The address and its query are never written to a log, the audit log or the conversation.
- **Group chats and channels need an @mention.** Microsoft delivers a message in a group chat or
  channel to a bot only when it is @mentioned, unless the Teams app is given resource-specific consent
  to receive all messages, which step 8 doesn't add
  ([Channel and group conversations](https://learn.microsoft.com/en-us/microsoftteams/platform/bots/how-to/conversations/channel-and-group-conversations)).
  By default the gateway also replies there only to a mention. Posting without one gets silence; that
  is expected, not a fault.
- **Replies are plain text with basic markdown.** When a turn puts something up for approval, the owner's reply
  ends with "(Waiting for your approval: open Approvals in the MindStone Console.)".
- **Approval cards** (#786). When the owner's own turn asks to let the sandbox reach a domain, to run a connector
  action (a calendar change, for one) or to rename the agent, the reply also carries a card with Approve and Reject:
  - **Who gets one:** only a sender whose Teams is linked to a MindStone Admin ("Linking Teams to MindStone
    accounts", below; linking needs Users' agents on), in the turn's own reply. An owner whose Teams isn't linked gets one line saying they can link it to decide here. No card goes out
    while replies wait for approval (`sendPolicy: approval_required`): those are decided in the Console. Persona,
    skill and memory proposals come as cards with
    [#787](https://github.com/MindStone-Agent/MindStone-Agent/issues/787); a held reply isn't decided in Teams.
  - **Who can use it:** only the person it was posted to, and only while the Console says they may decide approvals,
    read at each press and again just before the decision is applied. That is who the Console's Approvals page lets
    decide: an Admin holding `access:admin` and `manage:configs` (an account in a tenant needs `manage:configs` granted
    to it directly). Two things must agree: their Teams link's role (which each Console request signed in request
    scope refreshes; one signed before the newest one seen for that account never changes it), and the Console's own list of
    the people who may decide, which it signs and sends the gateway at start, every 60 seconds and after each change.
    A list or card dated more than 5 seconds ahead of the gateway's clock, as after the clock is set back, doesn't
    count. A list is good for 3 minutes. While the gateway holds no fresh list (the Console stopped or can't
    reach the gateway), no card is posted and a press says deciding is paused. Anyone else, in a group chat or
    channel too, is told so and nothing changes; they can still decide it on the Console's Approvals page.
  - **Role changes made outside the Console** (a direct database edit, or a capability taken from the Admin role)
    reach Teams with the Console's next list, within about 3 minutes: the host operator is trusted that far. A role
    change, disable, enable or delete in the Console, an automatic ban, and the Console's `ban-user` and `delete-user`
    scripts reach it at once.
  - **If the Console's database is restored from a backup, or a new Console is pointed at this gateway,** its lists
    are refused as behind (`mindstone doctor` says "Teams admin list refused: the Console's sequence is behind the
    gateway's") and cards stay paused. Run `mindstone channels teams-admins reset` on the gateway's host once; the
    Console's next list is then taken. The reset is audited.
  - **The same decision as the Console's.** A press runs the Console's own approve or reject: the same checks
    (approving a sandbox domain needs the advanced-settings permission, turned on in the Console for up to an hour),
    the same change, and the same audit line, which adds `via: "teams"` and the conversation. The approval records
    where it was decided (`decidedVia: "teams"`).
  - **For 24 hours.** After that the card says it has expired, and the approval stays on the Console's Approvals
    page. A card whose approval was already decided, in the Console or by an earlier press, says so and changes
    nothing.
  - **What it shows:** what the Console's Approvals list shows (the request, the domain for a network request, the
    agent), never the agent's reasoning or a secret. After a decision, the card in the chat changes to "Approved" or
    "Rejected" and when, for everyone. A press is answered within about 10 seconds; a decision that takes longer
    says it is still being decided, and the Approvals page shows the outcome.
  - **Older Teams clients** that can't answer a card's button in place get the outcome as a reply line.
  - **One card per reply.** A turn that raised more than one approval gets a card for the first one it can card, and
    the reply says how many more are waiting on the Console's Approvals page.
- **A long reply shows progress** (#784). While a turn the bot answers is running, Teams shows the bot
  typing: the connector sends a typing indicator after the first second and again every 4 seconds
  (Teams drops one after a few seconds), and stops when the turn ends, whether the reply is sent, held
  for approval, or the turn fails. Teams doesn't show typing in a channel, so there is none there.
  A typing indicator is sent directly: never queued and never retried, so a late retry can't show
  typing after the reply.
- **A turn still running past a threshold posts one line**, "Still working on your message.", once
  per turn, in 1:1 chats, group chats and channels. The threshold is `channels.teams.stillWorkingAfterSeconds`
  in the gateway's config: a whole number of seconds from 10 to 3600, 30 when unset. While replies
  wait for approval (`sendPolicy: approval_required`), this line is still sent: it is one of the
  gateway's fixed lines allowed without review, and each send is audited (`connector_notice_unreviewed`,
  with its id and the conversation, never its text). The line is sent once, directly: if Teams refuses it, it
  isn't tried again. The reply waits for it (and for a typing indicator on its way), up to 30 seconds, so it doesn't
  arrive after the reply. Like every Teams setting, a value out of range is refused when it is saved while Teams is
  on (saved with a warning while it is off); one written by hand on the host runs as 30, with a line in the gateway's
  log. A change applies after the gateway restarts.
- **After the line, a turn can still end without a reply.** A turn that fails or ends with no text posts nothing in
  Teams (the Teams card's status says why), and neither does one that ends with only proposals or whose reply is
  held for approval (both wait in the Console). Then "Still working on your message." is the last thing the person
  sees.
- **It only replies.** It never starts a conversation, so a person has to message the bot first.
- **With Users' agents on, a person's 1:1 chat can go to their own agent** once they link their Teams
  account: see [Linking Teams to MindStone accounts](#linking-teams-to-mindstone-accounts-users-agents).
- **While the endpoint is down** (the proxy stopped, DNS wrong, the gateway restarting or not
  running), messages sent to the bot never reach MindStone, and it has no way to fetch them later: it
  answers only what arrives at `/api/messages`. Don't count on Microsoft delivering them again; ask
  people to send them again once the endpoint is back. A reply that is already queued when the
  gateway restarts is still sent, because the connector remembers where each conversation's replies
  go.

## Linking Teams to MindStone accounts (Users' agents)

With Users' agents on (`multiUser.enabled`), each person can link their Teams account to their MindStone
account. Their messages to the bot in a **1:1 chat** then go to their own agent, as their own turn, the
same as a chat in the Console. **Group chats and channels are unchanged:** they always go to the agent the
connector uses (`routing.defaultAgentId`), linked or not. With Users' agents off, none of this applies:
nothing is taken for a code, and every message is answered as before.

**How a person links:**

1. In MindStone Console, open **Settings, Account, Microsoft Teams** and choose **Get a link code**. The
   code is four groups of four letters and digits joined by dashes, as shown, and it works once, for 10
   minutes.
2. In Teams, open a **1:1 chat** with the bot and send the code as the whole message, with its dashes
   (upper or lower case; a pasted code with formatting, or another dash such as an en dash, works too).
   The bot answers that the account is linked. That message never reaches a model and is never stored in
   a conversation.
3. Back in the Console, the card shows the Teams name that linked. Choose which of their agents answers in
   Teams. With no choice made, a User's first agent (the oldest one they made) answers. An Admin's default
   is the connector's agent, as before linking, and their own agents are offered after it.

**Switching agents from Teams (`/agent`):** in their 1:1 chat with the bot, a linked person can send `/agent` to
list their own agents (oldest first, the one answering marked) and `/agent <name>` to switch (any case). An exact name
wins; otherwise the start of a name is enough when only one of their agents begins that way. An Admin's list starts
with the shared agent, which `/agent shared` always chooses (an Admin's own agent named Shared is chosen on the card).
A switch is the same choice the Console's card shows, and a choice made on the card is the one `/agent` shows.
`/agent` is answered by MindStone itself: it never reaches a model and isn't stored. It must be the whole message:
text that only mentions /agent is an ordinary message.
- Another person's agent, or a name nobody has, gets "None of your agents goes by that name" (unless it is also the
  start of one of the person's own agents' names: then it matches that agent).
- A name that matches more than one of the person's agents switches neither: the bot lists those agents and asks
  for the exact name (or a choice on the Console's card).
- In a group chat or a channel, `/agent` never switches anything. When the bot is asked to answer (an @mention, or a
  trigger prefix) it answers "Use /agent in a 1:1 chat with me"; otherwise it's ignored.
- While Teams replies wait for approval, `/agent` switches nothing and answers "While your Admin reviews Teams
  replies, /agent can't switch agents...".
- When the agent chosen for Teams is gone or no longer the person's, Teams refuses their messages, and `/agent` says
  so and lists the agents they can choose instead.
- Each switch is audited (`teams_agent_switched`: the account, its role, the agent before and after; never the
  message). If the audit line can't be written, nothing switches and the bot says Teams linking isn't working. If the
  choice then can't be saved, a second line (`teams_agent_switch_not_saved`) says so, and the bot says it too.
- `/agent` is a typed command. Don't add it to the bot's command menu (the manifest's `commandLists`) yet: a menu pick
  sends the command's title as the message, and that hasn't been tested in a real tenant. A title without the slash
  would be an ordinary message to the person's agent.

**What stays the same:**

- **`allowedSenders` still applies first.** A Teams account the connector refuses gets no answer, and a
  code it sends is ignored.
- **A code anywhere but alone in a 1:1 chat, as shown, stops working.** In a group chat or a channel others
  can read it, and inside other text it would be stored with that text. A code typed another way (with
  spaces, slashes or no dashes, or with digits for its letters) is never confirmed either. In each case the
  bot throws the code away, doesn't store the message or pass it to a model, and (in a 1:1 chat, or when
  @mentioned) says why. Get a new code and send it alone in a 1:1 chat, as shown. Text that only looks like
  a code (letters in groups that aren't a live code) is an ordinary message.
- **One Teams account per MindStone account.** Linking again from another Teams account moves the link.
  The audit log records which Teams account linked and which one it replaced.

**Limits:** a person can ask for 5 codes in 10 minutes, and a Teams account can send 5 codes in 10
minutes. Past either, they wait.

**Replies that wait for approval:** with `sendPolicy: "approval_required"` on the Teams channel, replies
are held in the install's approval queue, which the Admin reads. A person's own agent's replies never go
there, so on such an install a linked person's 1:1 messages are answered by the connector's agent (the
shared agent), as before linking. People are told: their Console card says "Your Admin reviews Teams
replies before they're sent, so your Teams messages go to the shared agent, not your own", and so does the
bot's link confirmation. MindStone's own fixed notices, such as link confirmations, are sent without
review. Nothing an agent writes is. The gateway keeps an exact list of the notices that may skip review
(today: that confirmation; the two fixed `/agent` lines, sent while replies are reviewed and in a group chat or a channel; the "still working" line of a long reply; and the two lines a file that can't be read gets), sends nothing else that way, and audits each one it sends
(`connector_notice_unreviewed`, with the notice's id and the conversation, never its text). The Console's
Teams settings and status panel say the same next to the send policy.

**Unlinking and revoking:** a person can unlink in **Settings, Account, Microsoft Teams**. On the
**Users** page an Admin sees which accounts are linked, and since when, and can revoke one there. The
admin API's list (`GET /admin/teams/links`) also gives the Teams account and the agent chosen; never a
message. The Console revokes an account's link when the account is disabled (Disable, and Stop running
work, which tries again), before it is deleted (by an Admin, by its owner, or with the Console's
`delete-user` script), and when the Console bans it (with `BAN_VIOLATIONS` on): that revoke is retried
until the gateway confirms it or the ban ends, and if the Console can't record it, it is tried once and
the failure is logged. The Console's `ban-user` script removes the link too, with bans on or off. It
exits non-zero when the gateway doesn't confirm, and when the gateway's settings aren't set where it
runs (`--no-gateway` says the Console has no gateway). With bans off, the script records no ban, so the
account keeps its Console access and can link again with a new code. The Console counts a revoke as
done only when the gateway confirms it, which a gateway without its admin API enabled doesn't. With
bans on, a banned account can't get a link code or change its link's agent in the Console, but can
still see and remove its link; after the ban ends, it links again with a new code. A link revoked while
Users' agents were off stays revoked. After an unlink or a revoke, the next message from that Teams
account is answered as before linking. An account enabled again links again with a new code.

**When the chosen agent can't be used** (it was removed, or isn't that person's any more), the bot answers
"The agent you chose for Teams isn't available" and nothing is stored; the Console card says so too. They
choose another in the Console. An agent whose model the install doesn't have is answered in words, the
same as in the Console, with nothing stored.

**Where it's kept:** `<dataDir>/connectors/teams/links.json` (mode 600) holds each link (with the Teams
name that linked) and, for a code not yet used, only its SHA-256 hash and its expiry. If the file can't be
read, a linked person's message gets "Teams linking isn't working on this install right now" and is not
sent to any agent; the connector's status says why.

**Resetting a Teams conversation's classification level:** with data classification on, a person can reset
their own Teams conversation's level on one of their agents (the **Reset the classification level** button on their Teams card, which calls
`POST /user/agents/<id>/classification/reset`). The conversation continues in a new session, as an Admin's reset does for the connector's agent.

## Settings that stay on the gateway host

These can't be set from the Console, neither the Teams card nor the settings editor. The gateway
refuses a new value (`422`), with or without advanced settings. Removing one from the Console is
allowed, and values already in the config keep working. Set them in the gateway's config on the host.

- **Where the client secret, app ID and tenant ID are read from:** `tokenEnv`, `tokenFile`,
  `appIdEnv`, `appIdFile`, `tenantIdEnv` and `tenantIdFile`; and the certificate's files,
  `certificateFile` and `certificateKeyFile` (step 10, Route 3). The one exception is pointing `tokenFile`
  at the file the Console stores, `secrets/teams-app.secret` (step 10). The card clears the app ID and
  tenant ID settings set on the host when you save IDs in it, and says so first.
- **The token endpoint, `tokenUrl`:** any new value. It is normally left unset. Set on the host, it may
  only be the tenant's Microsoft Entra endpoint,
  `https://login.microsoftonline.com/<tenant id>/oauth2/v2.0/token`; anything else stops Test and the
  connector.
- **The signing keys' address, `openIdMetadataUrl`:** set on the host only, and only
  `https://login.botframework.com/...`.

The gateway's refusal calls these "service URLs and credential settings". For Teams that means the
token and signing-key addresses (`tokenUrl`, `openIdMetadataUrl`) and the `…Env` and `…File`
settings above. The card's **Service URLs** list (`allowedServiceUrls`) isn't affected: the card still
saves it (step 6), https on a Teams Bot Connector host only, and each host's root. An entry with a
path is saved with a warning.

Also:

- Test and the connector at startup refuse a client secret or certificate setting that names one of the
  gateway's own credentials, and a client secret setting that names another connector's token.
- A local stand-in for Microsoft (a loopback token endpoint, signing keys or service URL) is accepted
  only when the gateway's own environment sets `MINDSTONE_TEAMS_ALLOW_STUB=1`, as the smoke tests do;
  never set it on a real install.

## Removing it

Work from MindStone outwards, so nothing keeps sending to a bot that is gone.

| Remove | How | Who | Source |
|---|---|---|---|
| Teams in MindStone | On the card, turn **Teams is on** off. To remove the section, set `"teams": null` in the `channels` section of the settings editor and save. Restart the gateway. | Console Admin (turning it off needs no advanced settings; turn them on to edit the section) | This repository |
| The stored secret | Console: **Show configuration, system details, secrets and restart**, the stored secrets list, delete `teams-app.secret`. Or delete the file on the gateway host. | Console Admin with advanced settings, or the host's operator | This repository |
| What MindStone kept from Teams | After removing the section and restarting, delete the `connectors/teams` folder under the data folder (in the Docker stack, `/home/node/.mindstone-agent/data/connectors/teams` in the `gateway` container). It holds the conversation list and the reply queue, which keeps the text of recent replies. Teams conversations already in MindStone's transcripts and memory, and approval records from Teams turns, are not removed by these steps. | The host's operator | This repository |
| The public endpoint | Remove the proxy's site block (or the `@teams` route) and reload the proxy. Remove the DNS record if you made one for the bot. | The host's operator | Step 7 |
| The app, for one person | In Teams, **Apps > Manage your apps**, the bin icon at the app's scope, **Remove**. Microsoft says: "You can't remove personal bot activity entirely. If you remove the app and add it again, new communication with the bot appends to the previous conversation with it." | That person | [Upload your custom app](https://learn.microsoft.com/en-us/microsoftteams/platform/concepts/deploy-and-publish/apps-upload) |
| The app, in the org catalog | Teams admin center, the app's details page, **More commands > Actions > Delete**. | Teams Administrator | [Manage custom app policies and settings](https://learn.microsoft.com/en-us/microsoftteams/teams-custom-app-policies-and-settings) |
| Custom app settings you changed | Unassign and delete the setup policy you created; set the org-wide custom app setting back if you turned it on for this. | Teams Administrator | Same page |
| The Developer Portal app | Delete it in the Developer Portal. Microsoft says the app's **Administrator** owner role can delete the app. | An Administrator owner of the app | [Manage apps with Developer Portal](https://learn.microsoft.com/en-us/microsoftteams/platform/concepts/build-and-test/manage-your-apps-in-developer-portal) |
| The Azure Bot | Select the resource, **Delete**, confirm. Or, if it has its own resource group: first open the group and check that it holds nothing but the bot and what Azure created with it, then select **Delete resource group** and type its name. Deleting a resource group can't be undone. | Permission to delete it (for a group, the `Microsoft.Resources/subscriptions/resourceGroups/delete` action) | [Delete resource groups and resources](https://learn.microsoft.com/en-us/azure/azure-resource-manager/management/delete-resource-group) |
| The certificate | In the app registration, **Certificates & secrets > Certificates**, delete it. On the gateway host, delete the `certs` folder you made (step 10, Route 3). | An owner of the app registration; the host's operator for the files | [Add and manage app credentials](https://learn.microsoft.com/en-us/entra/identity-platform/how-to-add-credentials) |
| The client secret | In the app registration, **Certificates & secrets > Client secrets**, delete it. Then delete it from your password manager. Deleting the app registration (next row) also ends its use. | An owner of the app registration (owners manage their apps' credentials) | [Default user permissions](https://learn.microsoft.com/en-us/entra/fundamentals/users-default-permissions) |
| The app registration | **Entra ID > App registrations**, the app, **Overview > Delete**. It can be restored for 30 days. To remove it now: the **Deleted applications** tab, the app, **Delete permanently**, **Yes**. | Delete: at least Cloud Application Administrator, or an owner of the app (members can "Delete owned applications"). Delete permanently: Application Administrator, Cloud Application Administrator, Hybrid Identity Administrator or Application Owner. | [Remove a registered app](https://learn.microsoft.com/en-us/entra/identity-platform/howto-remove-app); [Restore or remove a deleted app](https://learn.microsoft.com/en-us/entra/identity-platform/howto-restore-app); [Default user permissions](https://learn.microsoft.com/en-us/entra/fundamentals/users-default-permissions) |
| Test users and licenses you created | Unassign the licenses in the Microsoft 365 admin center (**Users > Active users**, the user, **Licenses and Apps**), then delete the users (**Entra ID > Users**, the user, **Delete user**; restorable for 30 days). | Unassigning: at least License Administrator or User Administrator. Deleting users: at least User Administrator. | [Assign licenses to users](https://learn.microsoft.com/en-us/microsoft-365/admin/manage/assign-licenses-to-users); [Create, invite, and delete users](https://learn.microsoft.com/en-us/entra/fundamentals/how-to-create-delete-users) |
