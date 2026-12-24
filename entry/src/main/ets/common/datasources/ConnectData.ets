import { ConnectionInfo } from "proxy_core"
import { universalSearch } from "../utils/SmartSearchUtil"
import { BaseDataSource } from "./BaseDataSource"

const MAX_LIST_ITEMS: number = 1000

/**
 * 连接数据源
 */
@Observed
export class ConnectItemDataSource extends BaseDataSource<ConnectionInfo> {
  private dataArray: ConnectionInfo[] = []
  private lastDataArray: ConnectionInfo[] = []

  public totalCount(): number {
    return this.dataArray.length
  }

  public getData(index: number): ConnectionInfo {
    return this.dataArray[index]
  }

  public getTotslData(): ConnectionInfo[] {
    return this.dataArray
  }

  public addData(index: number, data: ConnectionInfo): void {
    this.dataArray.splice(index, 0, data)
    this.notifyDataAdd(index)
  }

  public pushData(data: ConnectionInfo[]): void {
    const capped = data.length > MAX_LIST_ITEMS ? data.slice(0, MAX_LIST_ITEMS) : data
    this.dataArray = capped
    // 缓存数组
    this.lastDataArray = this.dataArray
    this.notifyDataReload()
  }

  public searchData(keyword: string) {
    this.dataArray = universalSearch(this.dataArray, keyword, {
      fields: [
        'metadata.network',
        'metadata.host',
        'metadata.destinationIP',
      ],
      matchMode: 'all'
    })
    this.notifyDataReload()
  }

  public restoreData() {
    this.dataArray = this.lastDataArray
    this.notifyDataReload()
  }

  // 删除全部数据
  public clear(): void {
    this.empty()
    this.refresh()
  }

  public empty(): void {
    this.dataArray = []
    this.lastDataArray = []
  }
  public refresh(): void {
    this.notifyDataReload()
  }
}