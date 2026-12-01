-module(eta_outside_call_transformed).

%% A caller in a module that is built with `eta_transform'. The transform
%% rewrites the `gen_server:call/2' below to `eta_net:call/2'.
%%
%% Used by `eta_outside_reply_sut' for the statistic `outside_calls': a call
%% from a transformed module to a process outside the schedule is counted too.

-include_lib("eta/include/eta.hrl").

-export([ping/1]).

-spec ping(pid()) -> pong.
ping(Server) ->
    gen_server:call(Server, ping).
