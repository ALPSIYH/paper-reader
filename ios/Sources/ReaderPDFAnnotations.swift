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
        id=try c.decodeIfPresent(String.self,forKey:.id) ?? ""
        page=try c.decode(Int.self,forKey:.page)
        guard page > 0, page <= Int32.max else {
            throw DecodingError.dataCorruptedError(forKey: .page, in: c, debugDescription: "PDF 批注页码无效")
        }
        rects=try c.decodeIfPresent([Rect].self,forKey:.rects) ?? []
        color=try c.decodeIfPresent(String.self,forKey:.color) ?? "#ffd54f"
        text=try c.decodeIfPresent(String.self,forKey:.text) ?? ""
        note=try c.decodeIfPresent(String.self,forKey:.note) ?? ""
        createdAt=try c.decodeIfPresent(String.self,forKey:.createdAt) ?? ""
    }
    /// D68/8.6a explicitly compares each value within ±0.001. The desktop
    /// currently rounds to a thousandth; that would miss equal places across
    /// rounding-bin boundaries, so the user's stated tolerance takes precedence.
    static func sameRectangles(_ a:[Rect],_ b:[Rect])->Bool {
        guard !a.isEmpty,a.count==b.count else{return false}
        func near(_ lhs:Double,_ rhs:Double)->Bool {
            guard lhs.isFinite,rhs.isFinite else{return false}
            // Only absorb the operands' floating-point representation error at
            // the inclusive boundary (e.g. 0.101−0.1), not a wider PDF tolerance.
            return abs(lhs-rhs)<=0.001+max(lhs.ulp,rhs.ulp)
        }
        func matches(_ lhs:Rect,_ rhs:Rect)->Bool {
            near(lhs.x,rhs.x) && near(lhs.y,rhs.y) && near(lhs.w,rhs.w) && near(lhs.h,rhs.h)
        }
        // Rectangle order is immaterial. One-to-one matching avoids both
        // reusing one rectangle twice and a greedy match stealing a later match.
        var owners=Array(repeating:-1,count:b.count)
        func assign(_ index:Int,_ visited:inout [Bool])->Bool {
            for other in b.indices where !visited[other] && matches(a[index],b[other]) {
                visited[other]=true
                if owners[other] == -1 || assign(owners[other],&visited) {
                    owners[other]=index;return true
                }
            }
            return false
        }
        for index in a.indices {
            var visited=Array(repeating:false,count:b.count)
            if !assign(index,&visited) {return false}
        }
        return true
    }
    func samePlace(as other:ReaderPDFMark)->Bool {
        page==other.page && Self.sameRectangles(rects,other.rects)
    }
    // Mac shows different written comments at the same spot separately.
    func canCombine(with other: ReaderPDFMark) -> Bool {
        samePlace(as: other) && (note.isEmpty || other.note.isEmpty || note.utf8.elementsEqual(other.note.utf8))
    }
    static func deduplicated(_ marks:[ReaderPDFMark])->[ReaderPDFMark] {
        var output:[ReaderPDFMark]=[],byID:[String:Int]=[:]
        for mark in marks {
            let byIdentifier=mark.id.isEmpty ? nil:byID[mark.id]
            if let first=byIdentifier ?? output.firstIndex(where:{$0.canCombine(with:mark)}) {
                // Absorbed IDs remain aliases throughout this input, so a later
                // occurrence of that ID cannot reappear at another rectangle.
                if !mark.id.isEmpty {byID[mark.id]=first}
                if output[first].note.isEmpty && !mark.note.isEmpty {output[first].note=mark.note}
            } else {
                if !mark.id.isEmpty {byID[mark.id]=output.count}
                output.append(mark)
            }
        }
        return output
    }
    static func selection(_ selection:PDFSelection,in document:PDFDocument)->[ReaderPDFMark] {
        var byPage:[Int:[Rect]]=[:],words:[Int:[String]]=[:],needsPageRanges:Set<Int>=[]
        for line in selection.selectionsByLine() {
            for page in line.pages {
                let bounds=line.bounds(for:page),box=page.bounds(for:.cropBox)
                guard bounds.width>0,bounds.height>0,box.width>0,box.height>0 else{continue}
                let index=document.index(for:page)
                guard index>=0,index<document.pageCount else{continue}
                let number=index+1
                byPage[number,default:[]].append(Rect(bounds:bounds,cropBox:box))
                if line.pages.count==1,let text=line.string,!text.isEmpty {words[number,default:[]].append(text)}
                else {needsPageRanges.insert(number)}
            }
        }
        let text=(selection.string ?? "").replacingOccurrences(of:"\n",with:" ")
        return byPage.keys.sorted().map { number in
            let pageText:String
            if selection.pages.count<=1 {pageText=text}
            else if !needsPageRanges.contains(number),let lines=words[number],!lines.isEmpty {
                pageText=lines.joined(separator:" ").replacingOccurrences(of:"\n",with:" ")
            } else if let page=document.page(at:number-1) {
                // Never fall back to the full cross-page selection. PDFKit's
                // actual per-page ranges preserve only this page's selected text.
                let source=(page.string ?? "") as NSString
                pageText=(0..<selection.numberOfTextRanges(on:page)).compactMap { index -> String? in
                    let range=selection.range(at:index,on:page)
                    guard range.location != NSNotFound,range.location<=source.length,
                          range.length<=source.length-range.location else{return nil}
                    return source.substring(with:range)
                }.joined(separator:" ").replacingOccurrences(of:"\n",with:" ")
            } else {pageText=""}
            return ReaderPDFMark(page:number,rects:byPage[number] ?? [],text:pageText)
        }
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
        ReaderPDFMark.deduplicated(try readStored(id))
    }
    func readStored(_ id:String)throws->[ReaderPDFMark] {
        let target=url(id)
        guard FileManager.default.fileExists(atPath:target.path) else{return []}
        var marks = try JSONDecoder().decode([ReaderPDFMark].self,from:Data(contentsOf:target))
        if marks.contains(where: { $0.id.isEmpty }) {
            for i in marks.indices where marks[i].id.isEmpty { marks[i].id = UUID().uuidString }
            try persist(marks, id: id)
        }
        return marks
    }
    /// Read-modify-write is serialized and commits atomically. A corrupt existing
    /// sidecar throws instead of being replaced with an apparently empty list.
    func add(_ marks:[ReaderPDFMark],to id:String)throws->[ReaderPDFMark] {
        let current=ReaderPDFMark.deduplicated(try readStored(id)+marks)
        try save(current,id:id);return current
    }
    func update(_ markID:String,note:String?,remove:Bool,in id:String,expected:String?=nil)throws->[ReaderPDFMark] {
        let stored=try readStored(id), hit=stored.first { $0.id==markID }
        var current=ReaderPDFMark.deduplicated(stored)
        guard let index=current.firstIndex(where: { $0.id == markID }) ??
                current.firstIndex(where: { hit?.canCombine(with: $0) == true }) else {
            throw ReaderError.message("这条批注已不存在，请重新打开文献")
        }
        if let expected, current[index].note != expected {
            throw ReaderError.message("批注已有新内容，请保留草稿并重新打开批注")
        }
        if remove { current.remove(at: index) }
        else if let note { current[index].note = note }
        try save(current,id:id);return current
    }
    private func save(_ marks:[ReaderPDFMark],id:String)throws {
        #if canImport(ReaderSync)
        if self === Self.shared, let engine = MobileSyncLink.engine, let uid = MobileSyncLink.uid(id) {
            try writeTracked(marks, id: id, uid: uid, engine: engine)
            return
        }
        #endif
        try persist(marks, id: id)
    }
    func persist(_ marks:[ReaderPDFMark], id:String)throws {
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        try JSONEncoder().encode(marks).write(to:url(id),options:.atomic)
    }
}
