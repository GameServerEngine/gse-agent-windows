#!/usr/bin/perl
# The scheduler keeps its built-in game monitor job (gm_monitor_all) when the tasks file is read,
# never lists, deletes or writes it as a task, keeps scheduler.tasks, and does not add a task
# line twice. The scheduler subs are cut out of agent_core.pl (the script is not run).
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/..";
use Schedule::Cron;

my $dir = tempdir(CLEANUP => 1);
my $TASKS = "$dir/scheduler.tasks";
my $OK = 'Encryption checking OK';
my @logged;
sub logger { push @logged, join('', @_); }
sub SCHED_TASKS { $TASKS }
sub SCHED_PID { "$dir/scheduler.pid" }
sub gm_monitor_all { }
sub scheduler_dispatcher { }
sub scheduler_server_action { }
sub scheduler_stop { return -1 }
sub decrypt_param { return $_[0] }
sub decrypt_params { return @_ }
sub encode_base64 { return $_[0] }

open(my $fh, '<', "$FindBin::Bin/../agent_core.pl") or die $!;
my $src = do { local $/; <$fh> };
close($fh);
$src =~ s/\r\n/\n/g;
my $code = '';
# Helpers that only exist after the fix are skipped, so the old code fails on its behaviour.
for my $name (qw(scheduler_is_user_task scheduler_user_entries scheduler_remove_user_tasks
		scheduler_task_exists scheduler_add_task scheduler_del_task scheduler_edit_task
		scheduler_read_tasks scheduler_list_tasks)) {
	$code .= $1 . "\n" if $src =~ /^(sub \Q$name\E\n\{.*?^\})/ms;
}
our $cron;
{
	no warnings 'redefine';
	local $SIG{__WARN__} = sub { };
	eval $code; die $@ if $@;
}
# The tests must not start or kill a real scheduler: new objects never run.
{
	no warnings 'redefine';
	*Schedule::Cron::run = sub { };
}

sub new_cron {
	$cron = Schedule::Cron->new(\&scheduler_dispatcher, { nofork => 1, loglevel => 0, log => sub { } });
	$cron->add_entry("* * * * * *", \&scheduler_read_tasks);
	$cron->add_entry("* * * * * */5", \&gm_monitor_all);
}
sub write_tasks { open(my $o, '>', $TASKS) or die $!; print $o @_; close($o); }
sub slurp { open(my $i, '<', $TASKS) or return undef; local $/; my $t = <$i>; close($i); return $t; }
sub monitor_count { return scalar grep { ref($_->{dispatcher}) eq 'CODE' && $_->{dispatcher} == \&gm_monitor_all } $cron->list_entries(); }

new_cron();
write_tasks("0 3 * * * echo one\n30 4 * * * echo two\n");

is(scheduler_read_tasks(), 1, 'read returns 1');
is(monitor_count(), 1, 'game monitor survives the first read');
scheduler_read_tasks() for 1 .. 3;
is(monitor_count(), 1, 'game monitor survives repeated reads, and is not doubled');
is(scalar(grep { $_->{args}[0] && $_->{args}[0] =~ /^task_\d+$/ } $cron->list_entries()), 2, 'two user tasks, not duplicated');

my $list = scheduler_list_tasks($OK);
is_deeply([sort keys %$list], ['task_0', 'task_1'], 'list shows user tasks only');

is(scheduler_del_task('task_0', $OK), 1, 'delete returns 1');
is(slurp(), "30 4 * * * echo two\n", 'delete writes only the remaining user task');
new_cron(); scheduler_read_tasks();
is(scheduler_edit_task('task_0', '5 5 * * * echo edited', $OK), 1, 'edit returns 1');
is(slurp(), "5 5 * * * echo edited\n", 'edit writes the new line and no built-in entry');

new_cron(); scheduler_read_tasks();
scheduler_del_task('task_0', $OK);
ok(-e $TASKS, 'scheduler.tasks still exists after the last task is deleted');
is(slurp(), '', 'and it is empty');
new_cron(); scheduler_read_tasks();
is(monitor_count(), 1, 'game monitor survives an empty tasks file');

write_tasks("0 3 * * * echo one\n");
scheduler_add_task('0 3 * * * echo one', $OK);
is(slurp(), "0 3 * * * echo one\n", 'a line already in the file is not added twice');
scheduler_add_task('0 4 * * * echo new', $OK);
is(slurp(), "0 3 * * * echo one\n0 4 * * * echo new\n", 'a new line is appended');
ok(monitor_count() == 1, 'game monitor is registered on the new scheduler object');

done_testing();
