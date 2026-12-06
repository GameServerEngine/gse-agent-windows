# Task

Remove the remote_query RPC and the bundled php-query scripts.

## User Request

"we are not going to ever use it. I dont like dead code. I would suggest we remove it across the board."

## Problem

The panel's Remote query setting sent LGSL/GameQ queries to the agent, which ran them with php-cgi and bundled scripts; a host without php-cgi answered nothing and the panel's Game Monitor page ended with "REMOTE LGSL: BAD RESPONSE". Direct queries from the panel work.

## Root Cause

A second, fragile query path that nothing needs.

## Repositories Inspected

gse-panel, gse-agent-linux, gse-agent-windows.

## Changes

agent_core.pl: removed `sub remote_query` and its RPC dispatch entry; removed the php-query folder (lgsl and gameq feeds). Linux install.sh keeps php-query in its managed-directory list so an upgrade deletes the old copy. CHANGELOG.md.

## Verification

Linux: perl -c passes. Windows: same load limit as before the change (needs the Cygwin Cfg::Config module); the edit is the same removal. Not deployed to any game host.
