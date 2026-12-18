import Foundation
import PDFKit
import CryptoKit

/// Same wire format as macnative/Sources/Reader.swift: one-based page number,
/// one rectangle per selected line, normalized to the crop box's top-left.
struct ReaderPDFMark: Codable, Identifiable, Hashable, Sendable {
    struct Rect: Codable, Hashable, Sendable {
        var x: Double; var y: Double; var w: Double; var h: Double
        init(x: Double,y: Double,w: Double,h: Double) { self.x=x;self.y=y;self.w=w;self.h=h }
        init(bounds: CGRect, cropBox: CGRect) {
            x=(bounds.minX-cropBox.minX)/cropBox.width
            y=(cropBox.maxY-bounds.maxY)/cropBox.height
            w=bounds.width/cropBox.width;h=bounds.height/cropBox.height
        }
        func bounds(in cropBox: CGRect)->CGRect {
            CGRect(x:cropBox.minX+x*cropBox.width,y:cropBox.maxY-(y+h)*cropBox.height,
                   width:w*cropBox.width,height:h*cropBox.height)
        }
    }
    var id: String
    var page: Int
    var rects: [Rect]
    var color: String
    var text: String
    var note: String
    var createdAt: String
    init(id: String=UUID().uuidString,page: Int,rects: [Rect],color: String="#ffd54f",text: String,note: String="",
         createdAt: String=ISO8601DateFormatter().string(from:Date())) {
        self.id=id;self.page=page;self.rects=rects;self.color=color;self.text=text;self.note=note;self.createdAt=createdAt
    }
    init(from decoder:any Decoder)throws {
        let c=try decoder.container(keyedBy:CodingKeys.self)
        id=(try? c.decode(String.self,forKey:.id)) ?? UUID().uuidString
        page=try c.decode(Int.self,forKey:.page)
        rects=(try? c.decode([Rect].self,forKey:.rects)) ?? []
        color=(try? c.decode(String.self,forKey:.color)) ?? "#ffd54f"
        text=(try? c.decode(String.self,forKey:.text)) ?? ""
        note=(try? c.decode(String.self,forKey:.note)) ?? ""
        createdAt=(try? c.decode(String.self,forKey:.createdAt)) ?? ""
    }
    static func selection(_ selection:PDFSelection,in document:PDFDocument)->[ReaderPDFMark] {
        var byPage:[Int:[Rect]]=[:]
        for line in selection.selectionsByLine() {
            for page in line.pages {
                let bounds=line.bounds(for:page),box=page.bounds(for:.cropBox)
                guard bounds.width>0,bounds.height>0,box.width>0,box.height>0 else{continue}
                byPage[document.index(for:page)+1,default:[]].append(Rect(bounds:bounds,cropBox:box))
            }
        }
        let text=(selection.string ?? "").replacingOccurrences(of:"\n",with:" ")
        return byPage.keys.sorted().map { ReaderPDFMark(page:$0,rects:byPage[$0] ?? [],text:text) }
    }
}

actor ReaderPDFMarkStore {
    static let shared=ReaderPDFMarkStore()
    private let directory:URL
    init(directory:URL=ReaderPaths.support.appendingPathComponent("PDFAnnotations",isDirectory:true)) {
        self.directory=directory
    }
    private func url(_ id:String)->URL {
        let hash=SHA256.hash(data:Data(id.utf8)).map { String(format:"%02x",$0) }.joined()
        return directory.appendingPathComponent(hash+".json")
    }
    func load(_ id:String)throws->[ReaderPDFMark] {
        let target=url(id)
        guard FileManager.default.fileExists(atPath:target.path) else{return []}
        return try JSONDecoder().decode([ReaderPDFMark].self,from:Data(contentsOf:target))
    }
    /// Read-modify-write is serialized and commits atomically. A corrupt existing
    /// sidecar throws instead of being replaced with an apparently empty list.
    func add(_ marks:[ReaderPDFMark],to id:String)throws->[ReaderPDFMark] {
        var current=try load(id);current.append(contentsOf:marks);try save(current,id:id);return current
    }
    func update(_ markID:String,note:String?,remove:Bool,in id:String)throws->[ReaderPDFMark] {
        var current=try load(id)
        if remove {current.removeAll {$0.id==markID}}
        else if let index=current.firstIndex(where:{$0.id==markID}),let note {current[index].note=note}
        try save(current,id:id);return current
    }
    private func save(_ marks:[ReaderPDFMark],id:String)throws {
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        try JSONEncoder().encode(marks).write(to:url(id),options:.atomic)
    }
}
