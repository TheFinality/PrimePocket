import SwiftUI
import CoreBluetooth
import UIKit

private let service = CBUUID(string:"6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
private let rx = CBUUID(string:"6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
private let tx = CBUUID(string:"6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

final class Relay: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var status = "Ready to connect"
    @Published var active = false
    @Published var online = false
    @Published var key = ""
    @Published var last = ""
    @Published var count = 0
    @Published var pending = false
    @Published var paired = false
    private var manager: CBCentralManager!
    private var device: CBPeripheral?
    private var target: CBCharacteristic?
    private var code = ""
    private var input = Data()
    private var queue = [Data]()
    private var task: URLSessionDataTask?
    private var history = [[String:String]]()
    private var generation = 0
    private var bg: UIBackgroundTaskIdentifier = .invalid
    private var lastID = ""
    private let session = URLSession(configuration:.ephemeral)

    override init() {
        super.init()
        manager = CBCentralManager(delegate:self,queue:.main)
    }
    func centralManagerDidUpdateState(_ central:CBCentralManager) {
        if central.state != .poweredOn { status = "Enable Bluetooth and allow access"; active = false; clearLink() }
        else if active { start() } else { status = "Ready to connect" }
    }
    func start() {
        guard manager.state == .poweredOn else { status = "Bluetooth unavailable"; return }
        active = true
        status = "Looking for PrimePocket…"
        manager.scanForPeripherals(withServices:[service])
    }
    func stop() {
        active = false
        manager.stopScan()
        if let p = device { manager.cancelPeripheralConnection(p) }
        clearLink()
        status = "Disconnected"
    }
    func clearLink() {
        generation += 1
        task?.cancel(); task = nil; finishBackground()
        target = nil; device = nil; pending = false; paired = false
        input.removeAll(); queue.removeAll(); history.removeAll(); lastID = ""; code = ""
    }
    func centralManager(_ central:CBCentralManager,didDiscover p:CBPeripheral,advertisementData info:[String:Any],rssi RSSI:NSNumber) {
        guard active, device == nil else { return }
        let name = (info[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? ""
        guard name.hasPrefix("PrimeP") else { return }
        central.stopScan(); device = p; p.delegate = self
        status = "Connecting…"; central.connect(p)
    }
    func centralManager(_ central:CBCentralManager,didConnect p:CBPeripheral) { p.discoverServices([service]) }
    func centralManager(_ central:CBCentralManager,didDisconnectPeripheral p:CBPeripheral,error:Error?) {
        guard p === device else { return }
        clearLink(); if active { start() }
    }
    func centralManager(_ central:CBCentralManager,didFailToConnect p:CBPeripheral,error:Error?) {
        guard p === device else { return }
        clearLink(); if active { start() }
    }
    func peripheral(_ p:CBPeripheral,didDiscoverServices error:Error?) {
        guard let s=p.services?.first(where:{$0.uuid==service}) else { stop(); return }
        p.discoverCharacteristics([rx,tx],for:s)
    }
    func peripheral(_ p:CBPeripheral,didDiscoverCharacteristicsFor s:CBService,error:Error?) {
        target=s.characteristics?.first(where:{$0.uuid==rx})
        guard target != nil, let stream=s.characteristics?.first(where:{$0.uuid==tx}) else { stop();return }
        p.setNotifyValue(true,for:stream)
    }
    func peripheral(_ p:CBPeripheral,didUpdateNotificationStateFor c:CBCharacteristic,error:Error?) {
        guard p === device,c.isNotifying else { stop(); return }
        code=String(Int.random(in:100000...999999))
        pending=true;status="Run G2CHAT and enter its code here"
        send("PIN "+code)
    }
    func confirm(_ pin:String) {
        guard pending,!code.isEmpty,code==pin else {status="Check the code on your G2";return}
        pending=false;paired=true;status="Connected";send("READY")
    }
    func send(_ line:String) {
        let bytes=Array((line+"\n").utf8)
        let idle=queue.isEmpty
        for i in stride(from:0,to:bytes.count,by:20) {queue.append(Data(bytes[i..<min(i+20,bytes.count)]))}
        if idle { write() }
    }
    private func write() {
        if let p=device,let c=target,let chunk=queue.first {p.writeValue(chunk,for:c,type:.withResponse)}
    }
    func peripheral(_ p:CBPeripheral,didWriteValueFor c:CBCharacteristic,error:Error?) {
        guard p === device else { return }
        if error != nil {stop(); status="Bluetooth write failed";return}
        if !queue.isEmpty {queue.removeFirst()};write()
    }
    func peripheral(_ p:CBPeripheral,didUpdateValueFor c:CBCharacteristic,error:Error?) {
        guard p === device,paired,c.uuid==tx,let data=c.value else {return}
        input.append(data)
        while let i=input.firstIndex(of:10) {
            let line=String(decoding:input[..<i],as:UTF8.self)
            input.removeSubrange(...i)
            receive(line)
        }
        if input.count>512 {input.removeAll()}
    }
    func receive(_ line:String) {
        let fields=line.split(separator:" ",maxSplits:1)
        guard fields.count==2,let id=Int(fields[0]),id>0, String(id) != lastID, task == nil else {return}
        let q=String(fields[1]).trimmingCharacters(in:.whitespacesAndNewlines)
        guard !q.isEmpty,q.utf8.count<=240 else {return}
        lastID=String(id)
        if q.uppercased()=="NEW" {history=[];last="";answer(id,"Chat cleared.");return}
        if !online || q.uppercased()=="TEST" {answer(id,"iPhone received: "+q);return}
        guard key.hasPrefix("sk-"),count<20 else {answer(id,"Check API key or 20-request session limit.");return}
        var req=URLRequest(url:URL(string:"https://api.openai.com/v1/responses")!)
        req.timeoutInterval=30;req.httpMethod="POST"
        req.setValue("Bearer "+key,forHTTPHeaderField:"Authorization")
        req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        let body:[String:Any]=["model":"gpt-4.1-mini","store":false,"max_output_tokens":240,"instructions":"Answer briefly in plain ASCII, under 440 characters. Use ^ and * for math. No markdown.","input":history+[["role":"user","content":q]]]
        guard let payload=try? JSONSerialization.data(withJSONObject:body) else{return}
        req.httpBody=payload;count+=1;status="Waiting for OpenAI…"
        let stamp=generation
        bg=UIApplication.shared.beginBackgroundTask(withName:"Prime request") { [weak self] in
            self?.task?.cancel();self?.finishBackground()
        }
        task=session.dataTask(with:req){ [weak self] data,response,err in
            DispatchQueue.main.async {
                guard let self=self,self.generation==stamp else{return}
                self.task=nil
                let http=(response as? HTTPURLResponse)?.statusCode ?? 0
                var result=http==0 ? "Connection timed out or offline." : "OpenAI HTTP \(http). Check key and credit."
                if http==200,let data=data,let json=try? JSONSerialization.jsonObject(with:data) as? [String:Any],let output=json["output"] as? [[String:Any]] {
                    let parts=output.flatMap{$0["content"] as? [[String:Any]] ?? []}.compactMap{$0["text"] as? String}
                    result=parts.isEmpty ? "No text returned." : parts.joined(separator:" ")
                    self.history += [["role":"user","content":q],["role":"assistant","content":result]]
                    self.history=Array(self.history.suffix(6))
                }
                self.answer(id,result)
                DispatchQueue.main.asyncAfter(deadline:.now()+2){[weak self] in if self?.task==nil {self?.finishBackground()} }
            }
        }
        task?.resume()
    }
    private func finishBackground() {
        if bg != .invalid {UIApplication.shared.endBackgroundTask(bg);bg = .invalid}
    }
    func answer(_ id:Int,_ text:String) {
        let clean=String(text.unicodeScalars.map{Character($0.isASCII && $0.value>=32 && $0.value<127 ? String($0) : " ")})
        let value=String(clean.prefix(480))
        send("\(id) "+value);last=value;status="Reply sent"
    }
}

@main struct PrimePocket: App {
    @StateObject private var r=Relay()
    @State private var pin=""
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                Form {
                    Section("Pico W") {
                        Label(r.status,systemImage:r.paired ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
                        if r.pending {
                            TextField("Six digits from G2CHAT",text:$pin).keyboardType(.numberPad)
                            Button("Confirm calculator"){r.confirm(pin);pin=""}
                        }
                        Button(r.active ? "Disconnect" : "Connect"){if r.active {r.stop()} else {r.start()}}
                    }
                    Section("Reply mode") {
                        Toggle("Use OpenAI",isOn:$r.online)
                        if r.online {
                            SecureField("API key for this session",text:$r.key).autocorrectionDisabled().textInputAutocapitalization(.never)
                            Text("Requests this session: \(r.count) / 20")
                            Text("API charges apply. Each question and up to three previous exchanges go to OpenAI. The key stays in memory until cleared or the app exits.").font(.footnote)
                            Button("Clear key and disconnect"){r.key="";r.online=false;r.stop();r.last=""}
                        } else {
                            Text("Test mode echoes the calculator question over Bluetooth. No internet or key needed.").font(.footnote)
                        }
                    }
                    if !r.last.isEmpty {Section("Latest reply"){Text(r.last)}}
                }.navigationTitle("PrimePocket")
            }
        }
    }
}
