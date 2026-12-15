// Csc that yields its MSBuild node while the compilation runs (net_aspire:csc_yield=2).
//
// ToolTask honors YieldDuringToolExecution only while it waits for a tool process that it started itself
// (ToolTask.HandleToolNotifications). With the compiler server, ManagedCompiler.ExecuteTool sends the compilation to
// VBCSCompiler and waits for the reply without starting a process, so the stock Csc keeps its node for the whole
// compilation even with YieldDuringToolExecution="true". This subclass yields around the whole ExecuteTool instead:
// the compiler server request, or the csc.exe fallback.
using System.Threading;
using Microsoft.Build.Framework;
using Microsoft.CodeAnalysis.BuildTasks;

namespace Hobl.NetAspire
{
    public class HoblYieldingCsc : Csc
    {
        private string _workingDirectory;

        protected override string GetWorkingDirectory() => _workingDirectory ?? base.GetWorkingDirectory();

        protected override int ExecuteTool(string pathToTool, string responseFileCommands, string commandLineCommands)
        {
            if (!YieldDuringToolExecution || SkipCompilerExecution)
            {
                return base.ExecuteTool(pathToTool, responseFileCommands, commandLineCommands);
            }

            // While the node is yielded, MSBuild runs other requests on it and sets the process-wide current directory and
            // environment for them. ManagedCompiler takes the compilation's working directory, temp path and environment
            // from TaskEnvironment, which in multi-process mode reads that process state live, so pin a snapshot taken
            // before yielding. CreateWithProjectDirectoryAndEnvironment also sets a thread-static working directory used
            // by MSBuild's expander; create it on a throwaway thread so this request's thread is left as it was.
            TaskEnvironment original = TaskEnvironment;
            string directory = original.ProjectDirectory.Value;
            TaskEnvironment pinned = null;
            var thread = new Thread(() => pinned = TaskEnvironment.CreateWithProjectDirectoryAndEnvironment(directory, null));
            thread.Start();
            thread.Join();

            TaskEnvironment = pinned;
            _workingDirectory = directory;
            // ToolTask would yield again while it waits for a csc.exe fallback process, and a nested Yield throws.
            YieldDuringToolExecution = false;
            BuildEngine3.Yield();
            try
            {
                return base.ExecuteTool(pathToTool, responseFileCommands, commandLineCommands);
            }
            finally
            {
                BuildEngine3.Reacquire();
                YieldDuringToolExecution = true;
                TaskEnvironment = original;
                _workingDirectory = null;
            }
        }
    }
}
