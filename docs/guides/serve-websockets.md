# How to serve WebSockets

`livery_ws:upgrade/3` turns a request into a WebSocket session and hands
the stream to the `ws` library (erlang_ws), which runs a handler you
write. You need it when the client and the server both send messages
whenever they want, over one long-lived connection: chat, live updates,
collaborative editing. If only the server pushes, Server-Sent Events are
simpler.

## Route the upgrade

```erlang
router() ->
    livery_router:compile([
        {'_', <<"/chat">>, {?MODULE, chat}}
    ]).

chat(Req) ->
    livery_ws:upgrade(Req, chat_handler, #{}).
```

Route the path with `'_'`, not `<<"GET">>`. Over HTTP/1.1 the client
asks with `GET` and an `Upgrade` header; over HTTP/2 and HTTP/3 it asks
with an extended `CONNECT` (RFC 8441, RFC 9220). The same route and
handler serve all three.

## Write the session handler

The handler implements the `ws_handler` behaviour. This one answers
`ping` and sends the time every second:

```erlang
-module(chat_handler).
-behaviour(ws_handler).
-export([init/2, handle_in/2, handle_info/2, terminate/2]).

init(_Req, _Opts) ->
    erlang:send_after(1000, self(), tick),
    {ok, #{}}.

handle_in({text, <<"ping">>}, State) ->
    {reply, [{text, <<"pong">>}], State};
handle_in(_Frame, State) ->
    {ok, State}.

handle_info(tick, State) ->
    erlang:send_after(1000, self(), tick),
    Now = integer_to_binary(erlang:system_time(second)),
    {reply, [{text, Now}], State};
handle_info(_Msg, State) ->
    {ok, State}.

terminate(_Reason, _State) ->
    ok.
```

Every callback returns `{ok, State}`, `{reply, Frames, State}` or
`{stop, Reason, State}`. The session answers pings itself.

`init/2` runs in the session process, so `self()` is the session. Its
`Req` is a map with `method`, `path`, `query`, `headers` and `peer`.

## Push from another process

Send the session an Erlang message and handle it in `handle_info/2`, as
the tick above does, or send frames to it directly:

```erlang
notify(SessionPid, Text) ->
    ws:send(SessionPid, {text, Text}).
```

Keep the session pid where other processes can find it, for example by
joining a `pg` group in `init/2`. Messages that reach the session before
the handshake has finished are delivered once it is open.

## Refuse a connection

To answer with an HTTP status, decide before upgrading:

```erlang
chat(Req) ->
    case livery_req:header(<<"origin">>, Req) of
        <<"https://app.example.com">> ->
            livery_ws:upgrade(Req, chat_handler, #{});
        _ ->
            livery_resp:text(403, <<"forbidden">>)
    end.
```

Returning `{stop, Reason, State}` from `init/2` finishes the upgrade
handshake (sending `101` on HTTP/1.1 or `200` on HTTP/2 and HTTP/3) and
closes the stream immediately, and `terminate/2` receives `Reason` and
`State`. Return the three-element tuple: `{stop, Reason}` is refused as
a bad return value. On HTTP/2 and HTTP/3 the `200` response goes out
only after the session owns the stream, so frames the client sends
immediately after `200` are never dropped.

## Close a connection

Call `ws:close/3` with the session pid (`self()` inside the handler):

```erlang
restart(SessionPid) ->
    ws:close(SessionPid, 1012, <<"restarting">>).
```

The session sends the close frame, waits for the peer's, then calls
`terminate/2`. Codes 1012 (Service Restart), 1013 (Try Again Later) and
1014 (Bad Gateway) are accepted, and 4000 to 4999 are yours to define.
A code that must not appear on the wire, such as 1005, goes out as
1002.

Returning `{stop, Reason, State}` from a callback ends the session at
once, without the close handshake.

## Options

The map passed to `upgrade/3` reaches `init/2` as its second argument.
These keys also set up the session:

| Key | Default | Effect |
|---|---|---|
| `subprotocols` | no negotiation | `[binary()]`: the first one the client also offers is chosen; a client offering none is refused |
| `idle_timeout` | 60 seconds | close a session that received nothing for this long, in milliseconds; `infinity` never does |
| `max_frame_size` | 16 MiB | close with 1009 on a larger frame |
| `max_message_size` | 64 MiB | close with 1009 on a larger message |
| `compress` | `false` | `true` uses permessage-deflate (RFC 7692) with clients that offer it |

## Notes

- On success `upgrade/3` returns the `taken_over` sentinel: the stream
  belongs to the session, so do not stack middleware that changes the
  response after it.
- When the peer closes, `terminate/2` receives `{remote, Code, Reason}`,
  or `remote` for a close without a code.
- See `livery_ws_SUITE` for sessions over HTTP/1.1, HTTP/2 and HTTP/3,
  and `examples/livery_example_ws.erl` for a runnable server.

## See also

- Reference: `livery_ws`, and the erlang_ws docs for `ws_handler` and
  `ws`
- Guide: [Return Server-Sent Events](server-sent-events.md)
- Guide: [Serve WebTransport](serve-webtransport.md)
- Tutorial: [Build a complete service](../tutorials/build-a-complete-service.md)
