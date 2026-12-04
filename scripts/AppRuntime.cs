using System;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

namespace AtkBattery {
    public static class AppRuntime {
        public static string Version {get{var values=Assembly.GetExecutingAssembly().GetCustomAttributes(typeof(AssemblyInformationalVersionAttribute),false);return values.Length>0?((AssemblyInformationalVersionAttribute)values[0]).InformationalVersion:"unknown";}}
        internal static string ReadLineBounded(StreamReader reader,int limit){var result=new StringBuilder();for(;;){int c=reader.Read();if(c<0)return result.Length==0?null:result.ToString();if(c=='\n')return result.ToString();if(c=='\r')continue;if(result.Length>=limit)throw new InvalidDataException("Reader response exceeds its limit.");result.Append((char)c);}}
    }
    internal sealed class BoundedLineReader {
        readonly Stream input;
        readonly int limit;
        readonly Decoder decoder=Encoding.UTF8.GetDecoder();
        readonly byte[] bytes=new byte[4096];
        readonly char[] chars=new char[Encoding.UTF8.GetMaxCharCount(4096)];
        int next,count;
        bool eof,first=true;

        internal BoundedLineReader(Stream input,int limit){this.input=input;this.limit=limit;}

        internal string ReadLine(){
            var line=new StringBuilder();
            while(true){
                if(next==count){
                    if(eof)return line.Length==0?null:line.ToString();
                    int read=input.Read(bytes,0,bytes.Length);
                    eof=read==0;
                    count=decoder.GetChars(bytes,0,read,chars,0,eof);
                    next=0;
                    if(count==0)continue;
                    if(first){first=false;if(chars[0]=='\uFEFF')next++;if(next==count)continue;}
                }
                int start=next;
                while(next<count&&chars[next]!='\r'&&chars[next]!='\n')next++;
                int length=next-start;
                if(length>limit-line.Length)throw new InvalidDataException("Reader response exceeds its limit.");
                line.Append(chars,start,length);
                if(next<count&&chars[next++]=='\n')return line.ToString();
            }
        }
    }

    internal sealed class BoundedLinePump {
        readonly BlockingCollection<string> lines=new BlockingCollection<string>(8);
        readonly CancellationTokenSource stop=new CancellationTokenSource();
        Exception failure;

        internal BoundedLinePump(Stream input,int limit){
            var thread=new Thread(delegate(){Read(input,limit);}) {IsBackground=true,Name="Device Battery IPC stdout"};
            thread.Start();
        }

        void Read(Stream input,int limit){
            try{
                using(input){
                    var reader=new BoundedLineReader(input,limit);
                    while(!stop.IsCancellationRequested){
                        string line=reader.ReadLine();
                        if(line==null)break;
                        lines.Add(line,stop.Token);
                    }
                }
            }catch(Exception error){
                if(!stop.IsCancellationRequested)failure=error;
            }finally{lines.CompleteAdding();}
        }

        // True with a null line means EOF or shutdown. False means the wait timed out.
        internal bool TryRead(int milliseconds,CancellationToken token,out string line){
            token.ThrowIfCancellationRequested();
            line=null;
            if(stop.IsCancellationRequested)return true;
            if(lines.TryTake(out line,milliseconds,token)){
                if(stop.IsCancellationRequested)line=null;
                return true;
            }
            if(stop.IsCancellationRequested)return true;
            if(!lines.IsCompleted)return false;
            if(failure!=null)throw new IOException("Unable to read child process output.",failure);
            return true;
        }

        internal void Stop(){
            // Stop waiting for queued lines even if the child's pipe never closes.
            stop.Cancel();
            lines.CompleteAdding();
        }
    }

    internal sealed class ChildProcessJob:IDisposable {
        IntPtr handle;
        [StructLayout(LayoutKind.Sequential)] struct BasicLimits {public long ProcessTime,JobTime;public uint Flags;public UIntPtr MinWorking,MaxWorking;public uint ActiveLimit;public UIntPtr Affinity;public uint Priority,Scheduling;}
        [StructLayout(LayoutKind.Sequential)] struct Counters {public ulong Read,Write,Other,ReadBytes,WriteBytes,OtherBytes;}
        [StructLayout(LayoutKind.Sequential)] struct ExtendedLimits {public BasicLimits Basic;public Counters Io;public UIntPtr ProcessMemory,JobMemory,PeakProcess,PeakJob;}
        [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern IntPtr CreateJobObject(IntPtr security,string name);
        [DllImport("kernel32.dll",SetLastError=true)] static extern bool SetInformationJobObject(IntPtr job,int kind,ref ExtendedLimits limits,uint length);
        [DllImport("kernel32.dll",SetLastError=true)] static extern bool AssignProcessToJobObject(IntPtr job,IntPtr process);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
        internal ChildProcessJob(Process process){handle=CreateJobObject(IntPtr.Zero,null);var limits=new ExtendedLimits();limits.Basic.Flags=0x2000;if(handle==IntPtr.Zero||!SetInformationJobObject(handle,9,ref limits,(uint)Marshal.SizeOf(typeof(ExtendedLimits)))||!AssignProcessToJobObject(handle,process.Handle)){Dispose();try{if(!process.HasExited)process.Kill();}catch(InvalidOperationException){}throw new IOException("Unable to contain the device reader process.");}}
        public void Dispose(){IntPtr owned=Interlocked.Exchange(ref handle,IntPtr.Zero);if(owned!=IntPtr.Zero)CloseHandle(owned);}
    }
}
