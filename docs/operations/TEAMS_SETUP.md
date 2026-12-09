# Setting up Microsoft Teams

This is the Admin's guide to connecting MindStone to Microsoft Teams (#405). The MindStone side is
done in the Console: **Settings > Microsoft Teams**, or the connector step of guided setup. The
Microsoft side is done in the Microsoft Entra admin center, the Azure portal and the Teams admin
center, and nothing in MindStone creates or changes anything there.

The connector itself, and why it works the way it does, is in
[TEAMS_CONNECTOR_DESIGN.md](TEAMS_CONNECTOR_DESIGN.md) and [CONNECTORS.md](CONNECTORS.md). Its state
today: tested against a local stub of Microsoft's Bot Connector, not yet in a real tenant (the live
test is #405 part 2). It answers messages; it doesn't start conversations.

Every Microsoft step below was checked against the Microsoft Learn page cited with it, read on
2026-12-08. Microsoft renames menus from time to time; when a label here doesn't match what you see,
the cited page is the one to follow.

## What you need

- A Microsoft 365 tenant where you can register an app (at least the Application Developer role),
  create an Azure resource, and upload or approve a Teams app (a Teams Administrator, or a user an
  admin allows to upload custom apps).
- A public host name with HTTPS that can reach the MindStone gateway, for one path only:
  `/api/messages`. Microsoft's servers send each message there.

## 1. Register a single-tenant app in Microsoft Entra ID

The app registration is the bot's identity.

1. Sign in to the [Microsoft Entra admin center](https://entra.microsoft.com) and go to
   **Entra ID > App registrations > New registration**.
2. Give it a name (people can see it), and under **Supported account types** choose
   **Single tenant only - &lt;your tenant&gt;**. MindStone accepts messages from your own tenant only.
3. Select **Register**. On the app's **Overview** page, copy the **Application (client) ID**: this is
   the **App ID** in the Console.

Source: [Register an app in Microsoft Entra ID](https://learn.microsoft.com/en-us/entra/identity-platform/quickstart-register-app).

## 2. Create a client secret

1. In the app registration, go to **Certificates & secrets > Client secrets > New client secret**.
2. Add a description and choose an expiry. Secrets last at most 24 months, and Microsoft recommends
   less than 12. Put the expiry date in your calendar: when it passes, Teams stops working until you
   save a new secret.
3. Select **Add** and copy the secret's **Value** at once. Microsoft never shows it again after you
   leave the page.

In the Console, paste it into **Client secret**. MindStone stores it as a secret on the gateway and
never shows it again either: the page only says whether one is set. To rotate it, create a new secret
in Entra, save it in the Console, restart the gateway, then delete the old one in Entra.

Microsoft recommends a certificate or a federated credential instead of a client secret for
production. The connector supports a client secret only today.

Source: [Add and manage app credentials](https://learn.microsoft.com/en-us/entra/identity-platform/how-to-add-credentials).

## 3. Find your tenant ID

In the Microsoft Entra admin center, go to **Entra ID > Overview > Properties** and copy **Tenant
ID**. This is the **Tenant ID** in the Console. Activities from any other tenant are refused.

Source: [How to find your tenant ID](https://learn.microsoft.com/en-us/entra/fundamentals/how-to-find-tenant).

## 4. Create the Azure Bot resource with that app

1. In the [Azure portal](https://portal.azure.com), select **Create a resource**, search for `bot`,
   choose the **Azure Bot** card, and select **Create**.
2. Under **Microsoft App ID**, choose the **single-tenant** app type and **use the existing app
   registration** from step 1 (its app ID and your tenant ID). Microsoft no longer lets you create new
   multi-tenant bots (since July 31, 2025), and MindStone doesn't use them.
3. Select **Review + create**, then **Create**, then **Go to resource**.

Source: [Create an Azure Bot resource](https://learn.microsoft.com/en-us/azure/bot-service/abs-quickstart?view=azure-bot-service-4.0).

## 5. Set the messaging endpoint

In the Azure Bot resource, open **Configuration** and set **Messaging endpoint** to:

```
https://<your public host>/api/messages
```

Select **Apply**. Microsoft's Bot Connector sends every Teams message for the bot to this address.

Source: [Configure bot settings](https://learn.microsoft.com/en-us/azure/bot-service/bot-service-manage-settings?view=azure-bot-service-4.0).

## 6. Turn on the Microsoft Teams channel

In the Azure Bot resource, open **Channels** and select **Microsoft Teams**. Read and accept the
terms, choose your cloud on the **Messaging** tab (commercial for most tenants), and select
**Apply**.

If your tenant is in GCC, Teams sends messages from GCC's Bot Connector host. In the Console, open
**Advanced** and list that cloud's host under **Service URLs**:

| Cloud | Service URL to list |
|---|---|
| Public (default) | `https://smba.trafficmanager.net/` |
| GCC | `https://smba.infra.gcc.teams.microsoft.com/` |

List the host's root, as above. Microsoft's proactive-messaging page gives these hosts with a `/teams`
path, but the service URL in each incoming message carries a region path (`/amer/`, `/emea/` and
others) and an entry matches only URLs under its own path, so an entry with a path refuses replies
from other regions. The gateway saves one, with a warning.

With nothing listed, the connector allows `https://smba.trafficmanager.net/` (the public cloud).
The gateway accepts only https URLs on these hosts, because replies carry the bot's token to
whatever URL is listed.

**GCC High and DoD are not supported yet.** Those clouds need other Microsoft hosts for the token
(`login.microsoftonline.us`), the token's scope and issuer (`api.botframework.us`) and the signing keys
(`login.botframework.azure.us`), and the connector uses the commercial cloud's. A setting that switches
all four for a cloud is on the roadmap.

Sources: [Connect a bot to Microsoft Teams](https://learn.microsoft.com/en-us/azure/bot-service/channel-connect-teams?view=azure-bot-service-4.0);
the service URLs are from [Send proactive messages](https://learn.microsoft.com/en-us/microsoftteams/platform/bots/how-to/conversations/send-proactive-messages).

## 7. Expose only `/api/messages` through the reverse proxy

Microsoft's servers must reach `https://<your public host>/api/messages`. Nothing else on the gateway
should be reachable from the internet. With the Docker stack, the gateway listens on
`127.0.0.1:19789` and the Console on `127.0.0.1:3080` ([STACK_DEPLOYMENT.md](STACK_DEPLOYMENT.md)).

A Caddy example, with the bot on its own host name. A Caddy path matcher without a wildcard is an
exact match, so only `/api/messages` reaches the gateway and every other path gets `404`
([Caddy request matchers](https://caddyserver.com/docs/caddyfile/matchers),
[handle](https://caddyserver.com/docs/caddyfile/directives/handle),
[log](https://caddyserver.com/docs/caddyfile/directives/log), read on 2026-12-08):

```
teams.example.com {
    # Microsoft's Bot Connector POSTs here; this is the only path served.
    handle /api/messages {
        reverse_proxy 127.0.0.1:19789
    }
    handle {
        respond 404
    }
    # If you turn on access logs, keep the Authorization header out of them:
    # it carries a live Bot Connector token.
    log {
        format filter {
            request>headers>Authorization delete
        }
    }
}
```

What the gateway does at that path: every request needs a valid Bot Connector token, from your
tenant, naming an allowed service URL. Anything else is refused and counted as **rejected** on the
Console's status panel. The path is served only while the connector runs; before it starts (or when
it failed to start) the gateway's own authentication answers instead. Rate-limit the path at the
proxy if you can: anyone on the internet can send requests to it.

This is separate from people reaching the Console in a browser, which is
[STACK_DEPLOYMENT.md](STACK_DEPLOYMENT.md) section 3 today and browser access (#389) later. Keep the
two apart: don't send `/api/messages` to the Console, and don't expose the gateway's other paths.

## 8. Install the app in Teams

People can't chat with an Azure bot until it is part of a Teams app.

1. **Make the app package.** In the [Developer Portal for Teams](https://dev.teams.microsoft.com)
   (not available in GCC High or DoD),
   select **Apps > + New app**, give it a name and select **Add**. Fill in the basic information and
   icons, then under **Configure > App features** add a **Bot** and identify it by the app ID from step
   1 (in the manifest, `bots[].botId` must be the bot's Microsoft App ID). Choose the scopes you want:
   `personal` (1:1 chats), `groupChat` and `team`. Then either **Publish to org** from the Developer
   Portal, or download the app package (a zip of `manifest.json` and a color and an outline icon).
2. **Upload it.**
   - For a quick test by one person: in Teams, **Apps > Manage your apps > Upload an app > Upload a
     custom app**, and choose the zip. This needs custom app upload allowed for that user (the
     **Upload custom apps** setting in their app setup policy, and the org-wide custom app setting).
     Custom app upload isn't available in GCC High, DoD or Teams operated by 21Vianet.
   - For your organization: a Teams Administrator uploads the zip in the Teams admin center,
     **Teams apps > Manage apps > Upload new app** (or **Actions > Upload new app**). It appears in
     the org catalog after a few hours.
3. **Install it for people (optional).** An admin can preinstall the app so users don't have to add
   it. If your tenant uses app centric management: **Teams apps > Manage apps**, select the app,
   **Edit installs** (or **Users and groups > Installs > Install app**). Otherwise: **Teams apps >
   Setup policies**, edit a policy, and under **Installed apps** select **Add apps**. Policy changes
   can take a few hours.

Sources: [Developer Portal for Teams](https://learn.microsoft.com/en-us/microsoftteams/platform/concepts/build-and-test/teams-developer-portal),
[Manage apps with Developer Portal](https://learn.microsoft.com/en-us/microsoftteams/platform/concepts/build-and-test/manage-your-apps-in-developer-portal),
[the manifest's bots object](https://learn.microsoft.com/en-us/microsoft-365/extensibility/schema/root-bots),
[Package your app](https://learn.microsoft.com/en-us/microsoftteams/platform/concepts/build-and-test/apps-package),
[Upload your custom app](https://learn.microsoft.com/en-us/microsoftteams/platform/concepts/deploy-and-publish/apps-upload),
[Manage custom app policies and settings](https://learn.microsoft.com/en-us/microsoftteams/teams-custom-app-policies-and-settings),
[Preinstall Teams apps](https://learn.microsoft.com/en-us/microsoftteams/install-teams-apps),
[App setup policies](https://learn.microsoft.com/en-us/microsoftteams/teams-app-setup-policies).

## 9. Find the Entra object IDs of the people allowed to use it

MindStone answers only the people you list, by their Microsoft Entra **object ID** (a GUID). Email
addresses and user principal names don't work: a Teams message carries the object ID, not the
address.

For each person: in the [Azure portal](https://portal.azure.com), **Microsoft Entra ID > Users**,
search for them, select their name, and copy **Object ID** from the **Basic info** section of their
profile.

In the Console, put your own object ID under **Owners** (an owner's 1:1 chat gets the owner's
context, as on the other connectors) and anyone else under **Others allowed**. Messages from anyone
not listed get no reply and are counted as **denied**.

Source: [Find tenant ID, domain name, user object ID](https://learn.microsoft.com/en-us/partner-center/account-settings/find-ids-and-domain-names).

## 10. Save, test, turn on, restart

In the Console (advanced settings on):

1. Enter the App ID, Tenant ID, Client secret, Owners and Others allowed, and save.
2. Select **Test**. The gateway asks your tenant's Entra token endpoint for a Bot Connector token
   with the saved app ID and secret: the same request the connector makes before every reply. A
   pass means the app ID, secret and tenant ID belong together; it doesn't check the Azure Bot, the
   messaging endpoint or the proxy.
3. Turn Teams on and restart the gateway (the Console offers it when it can).
4. Send the bot a message in Teams. The status panel shows what reached `/api/messages`:
   **inbound** (messages that passed every check), **denied** (from someone not allowed), **rejected**
   (requests refused before they became messages, with the latest reason) and the last error.

If nothing arrives at all, check the messaging endpoint (step 5) and the proxy (step 7): from outside,
`curl -i -X POST https://<your public host>/api/messages` should answer `401` with the body
`{"error":"unauthorized"}` while the connector runs. A `401` whose body has `"ok":false` comes from the
gateway's own sign-in check: the request reached the gateway, but the connector isn't running (see the
status panel's last error). A rising **rejected** count during real use means a setting is wrong (app ID, tenant ID, service
URL), not an attack.

## Settings that stay on the gateway host

Where the client secret is read from (`tokenEnv`, `tokenFile`) and whose signing keys are trusted
(`openIdMetadataUrl`) are set on the gateway host, never from the Console: the admin API refuses a
change to them (`422`), except pointing `tokenFile` at the secret the Console stores
(`secrets/teams-app.secret`). The token endpoint (`tokenUrl`, normally left unset) may only be the
tenant's Microsoft Entra endpoint, `https://login.microsoftonline.com/<tenant id>/oauth2/v2.0/token`.
A client secret reference that names one of the gateway's own credentials, or another connector's
token, is refused by Test and by the connector at startup. A local stand-in for Microsoft (a loopback
token endpoint, signing keys or service URL) is accepted only when the gateway's own environment sets
`MINDSTONE_TEAMS_ALLOW_STUB=1`, as the smoke tests do; never set it on a real install. These rules fix
a credential-exposure issue reported privately (GHSA-95v5-rhf2-g45c).
