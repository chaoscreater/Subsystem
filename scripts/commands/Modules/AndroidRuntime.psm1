# AndroidRuntime.psm1: things modules expect of .NET that it does not do on
# Android. ShellFunctions.ps1 calls each once per app process.
Set-StrictMode -Version Latest

function Set-RuntimeLibraryList {
    # On a PC, .NET publishes the paths of every library that comes with it and
    # with PowerShell as TRUSTED_PLATFORM_ASSEMBLIES. A module that keeps its
    # libraries to itself reads that list to know which ones to leave to .NET.
    # Without it Microsoft.Graph.Authentication loads a second System.Memory,
    # and Connect-MgGraph fails with a TypeLoadException.
    #
    # -Path lists the libraries in the APK's assembly store, one file name per
    # line (written by setup.ps1). They are not files here, so the paths name
    # where a PC would have them. Returns $true when it set the list.
    param([Parameter(Mandatory)][string] $Path)
    if ([AppContext]::GetData('TRUSTED_PLATFORM_ASSEMBLIES')) { return $false }
    $paths = @(foreach ($name in [IO.File]::ReadAllLines($Path)) { if ($name) { [IO.Path]::Combine($PSHOME, $name) } })
    if (-not $paths) { throw "$Path names no libraries." }
    [AppContext]::SetData('TRUSTED_PLATFORM_ASSEMBLIES', $paths -join [IO.Path]::PathSeparator)
    $true
}

function Enable-ConsoleCancelEvent {
    # Console.CancelKeyPress is how .NET code hears about Ctrl+C. On Android,
    # adding a handler throws PlatformNotSupportedException, because .NET has no
    # signal registration there; Exchange Online adds one at every sign-in and
    # in each of its mailbox commands. .NET registers only when it holds no
    # registration yet, so giving it an inert one makes the event usable.
    #
    # Returns a delegate that raises the event as Ctrl+C does. The console's
    # Stop calls it (modules/ConsoleSession.psm1), so Stop ends a sign-in that
    # is waiting for its code.
    $hidden = [Reflection.BindingFlags]'NonPublic, Static'
    $registration = [Console].GetField('s_sigIntRegistration', $hidden)
    $raise = [Console].GetMethod('HandlePosixSignal', $hidden)
    $constructor = [Runtime.InteropServices.PosixSignalRegistration].GetConstructor([Reflection.BindingFlags]'NonPublic, Instance', [type[]]@())
    if (-not $registration -or -not $raise -or -not $constructor) { throw 'This .NET version keeps its console signal registration elsewhere.' }
    if ($null -eq $registration.GetValue($null)) { $registration.SetValue($null, $constructor.Invoke([object[]]@())) }

    # .NET drops the registration with the last handler, so one that does
    # nothing stays. Both delegates are compiled: they run on threads that have
    # no PowerShell runspace.
    $E = [Linq.Expressions.Expression]
    $sender = $E::Parameter([object], 'sender')
    $arguments = $E::Parameter([ConsoleCancelEventArgs], 'e')
    [Console]::add_CancelKeyPress($E::Lambda([ConsoleCancelEventHandler], $E::Empty(), [Linq.Expressions.ParameterExpression[]]@($sender, $arguments)).Compile())

    # A handler that throws would end the app, since nothing above it on a
    # thread-pool thread catches. Stop still stops the pipeline without it.
    $context = $E::Parameter([Runtime.InteropServices.PosixSignalContext], 'context')
    $guarded = $E::TryCatch($E::Call($raise, [Linq.Expressions.Expression[]]@($context)), $E::Catch([Exception], $E::Empty()))
    $E::Lambda([Action[Runtime.InteropServices.PosixSignalContext]], $guarded, [Linq.Expressions.ParameterExpression[]]@($context)).Compile()
}

function Enable-ConsoleText {
    # Text written with [Console]::Write goes to Android's system log, which
    # nobody using the app sees; Exchange Online prints its sign-in code this
    # way. Collect it in memory instead. Receive-ConsoleText
    # (modules/ConsoleSession.psm1) moves it to the tab whose command is
    # running, under the lock the synchronized writer itself takes.
    $text = [IO.StringWriter]::new()
    $writer = [IO.TextWriter]::Synchronized($text)
    [Console]::SetOut($writer)
    [Console]::SetError($writer)
    @{ Writer = $writer; Text = $text.GetStringBuilder() }
}

Export-ModuleMember -Function Set-RuntimeLibraryList, Enable-ConsoleCancelEvent, Enable-ConsoleText
